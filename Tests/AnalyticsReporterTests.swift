import Foundation
import Synchronization

func testAnalyticsReporter() {
    runSuite("Install identity survives upgrades and person traits are content-free") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure])
        defer { fixture.cleanup() }
        let existing = UUID().uuidString.lowercased()
        fixture.userDefaults.set(existing, forKey: InstallIdentity.storageKey)
        assertEqual(InstallIdentity.id(userDefaults: fixture.userDefaults), existing, "preserve the existing UUID exactly")
        let first = InstallIdentity.firstLaunchDay(userDefaults: fixture.userDefaults, now: Date(timeIntervalSince1970: 0))
        assertEqual(first, "1970-01-01", "persist only day precision")
        assertEqual(InstallIdentity.firstLaunchDay(userDefaults: fixture.userDefaults), first, "first observed launch stays stable")
        fixture.reporter.trackEvent("app_launched", properties: ["email": "private@example.com", "$set": "private words"])
        assertTrue(waitUntil { loadBufferedAnalyticsCaptures(from: fixture.bufferURL).count == 1 }, "capture is buffered")
        let capture = loadBufferedAnalyticsCaptures(from: fixture.bufferURL).first!
        assertEqual(capture.personProperties?["first_observed_at"], first, "correctly named trait preserves historical observed day")
        assertEqual(capture.personProperties?["observation_basis"], "first_observed_not_install", "backfilled date never claims installation")
        assertEqual(capture.distinctID, existing, "PostHog uses the install UUID")
        assertEqual(capture.personProperties?["analytics_opt_in"], "true", "opted-in trait is present")
        assertNil(capture.personProperties?["email"], "person never has an email")
        let payload = AnalyticsCaptureRequest(apiKey: "test", event: capture.event, distinctID: capture.distinctID,
            timestamp: capture.timestamp, properties: capture.properties, personProperties: capture.personProperties)
        let data = try! JSONEncoder().encode(payload)
        let json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        let properties = json["properties"] as! [String: Any]
        assertEqual((properties["$set"] as? [String: String])?["first_launch_at"], first, "person traits use a nested JSON object")
        assertEqual(properties["$geoip_disable"] as? Bool, true, "disable server-derived location enrichment")
        assertFalse(String(decoding: data, as: UTF8.self).contains("private"), "caller cannot inject personal properties")
    }

    runSuite("Install identity rejects non-UUID legacy values") {
        let name = "IdentityTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("private@example.com", forKey: InstallIdentity.storageKey)
        let id = InstallIdentity.id(userDefaults: defaults)
        assertNotNil(UUID(uuidString: id), "replace invalid identity with a random UUID")
        assertEqual(InstallIdentity.id(userDefaults: defaults), id, "replacement is stable")
    }

    runSuite("Usage digest is durably queued once and carries only bucketed metadata") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure, .networkFailure], includeUsageStore: true)
        defer { fixture.cleanup() }
        fixture.reporter.trackEvent("dictation_completed", properties: ["duration_bucket": "10_29s", "transcript_text": "Private words"])
        fixture.reporter.enqueueUsageDigests(includeCurrentDay: true)
        fixture.reporter.enqueueUsageDigests(includeCurrentDay: true)
        fixture.reporter.persistPendingCapturesNow()
        let digests = loadBufferedAnalyticsCaptures(from: fixture.bufferURL).filter { $0.event == "usage_digest" }
        assertEqual(digests.count, 1, "repeated quit/timer callbacks enqueue one digest")
        let digest = digests.first!
        assertEqual(digest.properties["dictations_completed"], "1", "count uses the count bucket")
        assertEqual(digest.properties["dictation_median_duration_bucket"], "10_29s", "median uses only histogram buckets")
        assertEqual(digest.properties["install_uuid"], digest.distinctID, "digest joins the same install")
        let payload = AnalyticsCaptureRequest(apiKey: "test", event: digest.event, distinctID: digest.distinctID,
            timestamp: digest.timestamp, properties: digest.properties, uuid: digest.id, personProperties: digest.personProperties,
            aggregateProperties: digest.aggregateProperties)
        let json = String(decoding: try! JSONEncoder().encode(payload), as: UTF8.self)
        assertTrue(json.contains("capture_quality_counts"), "quality is a JSON aggregate object")
        assertFalse(json.contains("Private words"), "no capture content enters the digest")
        let reloaded = UsageHealthStore(userDefaults: fixture.userDefaults)
        assertEqual(reloaded.pendingDigests(includeCurrentDay: true, now: Date(timeIntervalSince1970: 2_000)).count, 0, "restart retains sent-day marker")
        AnalyticsPreferences.setEnabled(false, userDefaults: fixture.userDefaults)
        fixture.reporter.trackEvent("dictation_completed")
        fixture.reporter.enqueueUsageDigests(includeCurrentDay: true)
        assertNil(fixture.userDefaults.data(forKey: UsageHealthStore.storageKey), "opt-out clears rollups")
        assertFalse(FileManager.default.fileExists(atPath: fixture.bufferURL.path), "opt-out clears unsent digests and person traits")
    }

    runSuite("App active day is sent once per local day and stops after opt-out") {
        let calendar = Calendar.current
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_800_000_000))!
        let clock = AnalyticsTestClock(noon)
        let fixture = makeAnalyticsReporterFixture(
            responses: Array(repeating: .networkFailure, count: 8),
            clock: { clock.now }
        )
        defer { fixture.cleanup() }
        func activeDays() -> [PendingAnalyticsCapture] {
            fixture.reporter.persistPendingCapturesNow()
            return loadBufferedAnalyticsCaptures(from: fixture.bufferURL).filter { $0.event == "app_active_day" }
        }

        fixture.reporter.runMinuteTick()
        fixture.reporter.runMinuteTick()
        assertTrue(waitUntil { activeDays().count == 1 }, "two timer ticks on the same day send one event")
        assertEqual(activeDays().first?.distinctID, InstallIdentity.id(userDefaults: fixture.userDefaults), "event joins the anonymous install")

        clock.now = calendar.date(byAdding: .day, value: 1, to: noon)!
        fixture.reporter.runMinuteTick()
        assertTrue(waitUntil { activeDays().count == 2 }, "the next local day sends a second event")

        let storedDay = fixture.userDefaults.string(forKey: AnalyticsReporter.activeDayStorageKey)
        AnalyticsPreferences.setEnabled(false, userDefaults: fixture.userDefaults)
        clock.now = calendar.date(byAdding: .day, value: 2, to: noon)!
        fixture.reporter.trackActiveDayIfNeeded()
        assertEqual(fixture.userDefaults.string(forKey: AnalyticsReporter.activeDayStorageKey), storedDay, "opted-out days are not recorded")
    }

    runSuite("A daily task that isn't ready is ticked again the same day, and the ticks stop once it settles") {
        final class DailyWork: @unchecked Sendable {
            private let lock = NSLock()
            private var _runs = 0
            private var _unsettled = true
            var runs: Int { lock.withLock { _runs } }
            var unsettled: Bool {
                get { lock.withLock { _unsettled } }
                set { lock.withLock { _unsettled = newValue } }
            }
            func run() -> Bool { lock.withLock { _runs += 1; return _unsettled } }
        }
        let work = DailyWork()
        let fixture = makeAnalyticsReporterFixture(
            responses: Array(repeating: .networkFailure, count: 8),
            includeUsageStore: true,
            runDailyTasks: { work.run() },
            followUpTickInterval: 0.01
        )
        defer { fixture.cleanup() }

        fixture.reporter.runMinuteTick()
        assertTrue(waitUntil { work.runs >= 3 }, "a not-ready task gets more ticks without a day change")
        work.unsettled = false
        assertTrue(waitUntil { !fixture.reporter.hasScheduledFollowUpTickForTesting() }, "a settled day leaves no tick armed")
        let runsAfterSettling = work.runs
        _ = fixture.reporter.submittedCaptureCountForTesting() // delivery-queue barrier
        assertEqual(work.runs, runsAfterSettling, "no idle ticks once every task is settled")
    }

    runSuite("A daily task that never gets ready stops getting ticks once the retry budget is spent") {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _runs = 0
            var runs: Int { lock.withLock { _runs } }
            func run() -> Bool { lock.withLock { _runs += 1 }; return true }
        }
        let counter = Counter()
        let fixture = makeAnalyticsReporterFixture(
            responses: Array(repeating: .networkFailure, count: 8),
            includeUsageStore: true,
            runDailyTasks: { counter.run() },
            followUpTickInterval: 0.001,
            maxFollowUpTicks: 4
        )
        defer { fixture.cleanup() }

        fixture.reporter.runMinuteTick()
        assertTrue(waitUntil { counter.runs >= 5 && !fixture.reporter.hasScheduledFollowUpTickForTesting() },
                   "the follow-up streak ends")
        _ = fixture.reporter.submittedCaptureCountForTesting() // delivery-queue barrier
        assertEqual(counter.runs, 5, "the first tick plus at most four follow-ups")
        assertFalse(fixture.reporter.hasScheduledFollowUpTickForTesting(), "no tick armed past the cap")
    }

    runSuite("Opting out cancels an armed follow-up tick") {
        let fixture = makeAnalyticsReporterFixture(
            responses: Array(repeating: .networkFailure, count: 8),
            observePreferenceChanges: true,
            includeUsageStore: true,
            runDailyTasks: { true }
        )
        defer { fixture.cleanup() }
        fixture.reporter.runMinuteTick()
        assertTrue(fixture.reporter.hasScheduledFollowUpTickForTesting(), "an unsettled task arms a follow-up")
        AnalyticsPreferences.setEnabled(false, userDefaults: fixture.userDefaults)
        assertTrue(waitUntil { !fixture.reporter.hasScheduledFollowUpTickForTesting() }, "opt-out cancels it")
    }

    runSuite("Turning analytics on mid-session sends app_active_day right away, not at midnight") {
        let fixture = makeAnalyticsReporterFixture(
            responses: Array(repeating: .networkFailure, count: 8),
            observePreferenceChanges: true,
            autostart: false,
            includeUsageStore: true
        )
        defer { fixture.cleanup() }
        AnalyticsPreferences.setEnabled(false, userDefaults: fixture.userDefaults)
        fixture.start()
        assertNil(fixture.userDefaults.string(forKey: AnalyticsReporter.activeDayStorageKey), "nothing recorded while off")

        AnalyticsPreferences.setEnabled(true, userDefaults: fixture.userDefaults)
        assertTrue(waitUntil {
            fixture.reporter.persistPendingCapturesNow()
            return loadBufferedAnalyticsCaptures(from: fixture.bufferURL).contains { $0.event == "app_active_day" }
        }, "the opt-in ticks at once")
    }

    runSuite("App first launch is sent once, only for a brand-new install") {
        let fixture = makeAnalyticsReporterFixture(responses: Array(repeating: .networkFailure, count: 8))
        defer { fixture.cleanup() }
        func firstLaunches() -> [PendingAnalyticsCapture] {
            fixture.reporter.persistPendingCapturesNow()
            return loadBufferedAnalyticsCaptures(from: fixture.bufferURL).filter { $0.event == "app_first_launch" }
        }

        fixture.reporter.trackFirstLaunchIfNeeded(isFreshInstall: true, installMethod: "homebrew")
        fixture.reporter.trackFirstLaunchIfNeeded(isFreshInstall: true, installMethod: "homebrew")
        assertTrue(waitUntil { firstLaunches().count == 1 }, "a second call on the same install sends nothing")
        let capture = firstLaunches().first
        assertEqual(capture?.properties["install_method"], "homebrew", "install method is the event's own property")
        assertEqual(capture?.distinctID, InstallIdentity.id(userDefaults: fixture.userDefaults), "event joins the anonymous install")
        assertTrue(fixture.userDefaults.bool(forKey: FirstLaunchTelemetry.reportedKey), "marker is stored")

        let upgrade = makeAnalyticsReporterFixture(responses: Array(repeating: .networkFailure, count: 8))
        defer { upgrade.cleanup() }
        upgrade.reporter.trackFirstLaunchIfNeeded(isFreshInstall: false, installMethod: "dmg")
        upgrade.reporter.persistPendingCapturesNow()
        assertEqual(loadBufferedAnalyticsCaptures(from: upgrade.bufferURL).filter { $0.event == "app_first_launch" }.count, 0,
                    "an existing install never sends it")
        assertTrue(upgrade.userDefaults.bool(forKey: FirstLaunchTelemetry.reportedKey), "an existing install is marked so a later launch cannot send it")

        let optedOut = makeAnalyticsReporterFixture(responses: [.networkFailure], analyticsEnabled: { false })
        defer { optedOut.cleanup() }
        optedOut.reporter.trackFirstLaunchIfNeeded(isFreshInstall: true, installMethod: "dmg")
        assertFalse(optedOut.userDefaults.bool(forKey: FirstLaunchTelemetry.reportedKey), "opted-out launches leave the marker alone")
    }

    runSuite("First launch baseline and install method read only local markers") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure])
        defer { fixture.cleanup() }
        assertFalse(FirstLaunchTelemetry.hasExistingInstall(userDefaults: fixture.userDefaults), "an empty defaults domain is a fresh install")
        for key in FirstLaunchTelemetry.existingInstallKeys {
            let defaults = UserDefaults(suiteName: "FirstLaunch.\(UUID().uuidString)")!
            defaults.set("x", forKey: key)
            assertTrue(FirstLaunchTelemetry.hasExistingInstall(userDefaults: defaults), "\(key) marks an existing install")
        }

        FirstLaunchTelemetry.resetLaunchBaselineForTesting()
        assertFalse(FirstLaunchTelemetry.launchBaselineIsFreshInstall, "no baseline means assume an existing install")
        FirstLaunchTelemetry.captureLaunchBaseline(userDefaults: fixture.userDefaults)
        fixture.userDefaults.set("1.1.78", forKey: DictationShortcutUpgrade.lastLaunchedAppVersionKey)
        assertTrue(FirstLaunchTelemetry.launchBaselineIsFreshInstall, "keys written after the baseline do not change it")
        FirstLaunchTelemetry.resetLaunchBaselineForTesting()

        assertEqual(FirstLaunchTelemetry.installMethod(directoryExists: { $0 == "/opt/homebrew/Caskroom/transcripted" }), "homebrew", "Apple silicon Homebrew")
        assertEqual(FirstLaunchTelemetry.installMethod(directoryExists: { $0 == "/usr/local/Caskroom/transcripted" }), "homebrew", "Intel Homebrew prefix")
        assertEqual(FirstLaunchTelemetry.installMethod(directoryExists: { _ in false }), "dmg", "no cask record means the DMG")
    }

    runSuite("Undelivered app active day events outlive the 24-hour retry window") {
        let store = AnalyticsDeliveryBufferStore(fileURL: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("unused-\(UUID().uuidString).json"))
        let now = Date(timeIntervalSince1970: 10 * 24 * 60 * 60)
        let threeDaysAgo = now.timeIntervalSince1970 - 3 * 24 * 60 * 60
        let kept = store.cappedRecords([
            makePendingAnalyticsCapture(id: "active", event: "app_active_day", enqueuedAt: threeDaysAgo),
            makePendingAnalyticsCapture(id: "launch", event: "app_launched", enqueuedAt: threeDaysAgo),
        ], now: now)
        assertEqual(kept.map(\.id), ["active"], "an offline day's active ping is still retried; ordinary events expire")
    }

    runSuite("AnalyticsRuntimeConfiguration prefers Transcripted overrides before legacy Draft") {
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AnalyticsReporterTests-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default

        defer { try? fm.removeItem(at: appSupport) }

        let transcriptedOverrides = appSupport
            .appendingPathComponent("Transcripted", isDirectory: true)
            .appendingPathComponent("observability-overrides.plist")
        let draftOverrides = appSupport
            .appendingPathComponent("Draft", isDirectory: true)
            .appendingPathComponent("observability-overrides.plist")

        try? fm.createDirectory(at: transcriptedOverrides.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: draftOverrides.deletingLastPathComponent(), withIntermediateDirectories: true)

        NSDictionary(dictionary: [
            AnalyticsInfoPlistKeys.apiKeyInfoKey: "transcripted-key",
        ]).write(to: transcriptedOverrides, atomically: true)
        NSDictionary(dictionary: [
            AnalyticsInfoPlistKeys.apiKeyInfoKey: "draft-key",
        ]).write(to: draftOverrides, atomically: true)

        let value = AnalyticsRuntimeConfiguration.localOverrideValue(
            forKey: AnalyticsInfoPlistKeys.apiKeyInfoKey,
            appSupportDirectory: appSupport
        )

        assertEqual(value, "transcripted-key", "Transcripted override should win over legacy Draft fallback")
    }

    runSuite("AnalyticsRuntimeConfiguration falls back to Draft overrides for legacy local secrets") {
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AnalyticsReporterTests-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default

        defer { try? fm.removeItem(at: appSupport) }

        let draftOverrides = appSupport
            .appendingPathComponent("Draft", isDirectory: true)
            .appendingPathComponent("observability-overrides.plist")

        try? fm.createDirectory(at: draftOverrides.deletingLastPathComponent(), withIntermediateDirectories: true)
        NSDictionary(dictionary: [
            AnalyticsInfoPlistKeys.hostInfoKey: "https://legacy.example.com",
        ]).write(to: draftOverrides, atomically: true)

        let value = AnalyticsRuntimeConfiguration.localOverrideValue(
            forKey: AnalyticsInfoPlistKeys.hostInfoKey,
            appSupportDirectory: appSupport
        )

        assertEqual(value, "https://legacy.example.com", "legacy Draft override should still work when Transcripted override is absent")
    }

    runSuite("AnalyticsReporter default properties include exact build metadata") {
        let properties = AnalyticsReporter.defaultProperties(
            distinctID: "anonymous-device",
            sessionID: "session-1",
            infoDictionary: [
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "456",
                AnalyticsInfoPlistKeys.buildChannelInfoKey: "local",
                AnalyticsInfoPlistKeys.buildRevisionInfoKey: "abc123def456",
            ],
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )

        assertEqual(properties["distinct_id"], "anonymous-device", "distinct id should be included")
        assertEqual(properties["app_version"], "1.2.3", "app version should be included")
        assertEqual(properties["build_version"], "456", "build version should be included")
        assertEqual(properties["build_channel"], "local", "build channel should distinguish local builds from shipped builds")
        assertEqual(properties["build_revision"], "abc123def456", "build revision should distinguish same-version main builds")
        assertEqual(properties["os_major"], "15", "OS major version should be included")
        assertEqual(properties["session_id"], "session-1", "sanitized session id should be included")
    }

    runSuite("AnalyticsRuntimeConfiguration accepts safe local build metadata overrides") {
        let info: [String: Any] = [
            AnalyticsInfoPlistKeys.buildChannelInfoKey: "release",
            AnalyticsInfoPlistKeys.buildRevisionInfoKey: "abc123def456",
        ]
        let environment = [
            AnalyticsRuntimeConfiguration.buildChannelEnvironmentKey: "local",
            AnalyticsRuntimeConfiguration.buildRevisionEnvironmentKey: "main.20260619",
        ]

        assertEqual(
            AnalyticsRuntimeConfiguration.buildChannel(environment: environment, infoDictionary: info),
            "local",
            "local analytics build channel override should win"
        )
        assertEqual(
            AnalyticsRuntimeConfiguration.buildRevision(environment: environment, infoDictionary: info),
            "main.20260619",
            "local analytics build revision override should win"
        )
    }

    runSuite("AnalyticsRuntimeConfiguration sends nothing from automated launches") {
        let info: [String: Any] = [AnalyticsInfoPlistKeys.apiKeyInfoKey: "phc_bundle"]

        assertEqual(
            AnalyticsRuntimeConfiguration.apiKey(environment: ["POSTHOG_API_KEY": "phc_env"], infoDictionary: info),
            "phc_env",
            "a normal launch keeps its analytics key"
        )
        for key in AutomatedLaunchEnvironment.keys {
            // The report keys carry a path; the generic harness key must be "1".
            let value = key == AutomatedLaunchEnvironment.harnessKey ? "1" : "/tmp/report.json"
            let environment = [key: value, "POSTHOG_API_KEY": "phc_env"]
            assertTrue(
                AutomatedLaunchEnvironment.isActive(environment: environment),
                "\(key) marks an automated launch"
            )
            assertNil(
                AnalyticsRuntimeConfiguration.apiKey(environment: environment, infoDictionary: info),
                "\(key) launches must not report a fake new install"
            )
        }
        assertFalse(
            AutomatedLaunchEnvironment.isActive(environment: ["TRANSCRIPTED_DISABLE_FILE_LOGGER": "1"]),
            "unrelated test switches do not silence analytics"
        )
    }

    runSuite("AnalyticsRuntimeConfiguration rejects unsafe build metadata") {
        let info: [String: Any] = [
            AnalyticsInfoPlistKeys.buildChannelInfoKey: "/Users/jane/build",
            AnalyticsInfoPlistKeys.buildRevisionInfoKey: "person@example.com",
        ]
        let environment = [
            AnalyticsRuntimeConfiguration.buildChannelEnvironmentKey: "release\nbeta",
            AnalyticsRuntimeConfiguration.buildRevisionEnvironmentKey: "sk-private",
        ]

        assertEqual(
            AnalyticsRuntimeConfiguration.buildChannel(environment: environment, infoDictionary: info),
            "unknown",
            "unsafe build channels should not become analytics metadata"
        )
        assertEqual(
            AnalyticsRuntimeConfiguration.buildRevision(environment: environment, infoDictionary: info),
            "unknown",
            "unsafe build revisions should not become analytics metadata"
        )
    }

    runSuite("AnalyticsReporter keeps caller build metadata over current defaults") {
        let properties = AnalyticsReporter.captureProperties(
            sanitizedProperties: [
                "app_version": "1.2.2",
                "build_version": "455",
            ],
            distinctID: "anonymous-device",
            sessionID: "session-1",
            infoDictionary: [
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "456",
            ],
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )

        assertEqual(properties["app_version"], "1.2.2", "caller app version should win")
        assertEqual(properties["build_version"], "455", "caller build version should win")
        assertEqual(properties["distinct_id"], "anonymous-device", "default distinct id should remain")
        assertEqual(properties["session_id"], "session-1", "default session id should remain")
    }

    runSuite("AnalyticsReporter default properties fall back when build metadata is unavailable") {
        let properties = AnalyticsReporter.defaultProperties(
            distinctID: "anonymous-device",
            sessionID: "session-1",
            infoDictionary: [:],
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )

        assertEqual(properties["app_version"], "unknown", "missing app version should not remove default metadata")
        assertEqual(properties["build_version"], "unknown", "missing build version should not remove default metadata")
        assertEqual(properties["build_channel"], "unknown", "missing build channel should not remove default metadata")
        assertEqual(properties["build_revision"], "unknown", "missing build revision should not remove default metadata")
        assertEqual(properties["os_major"], "15", "OS major version should still be present")
    }

    runSuite("AnalyticsReporter default properties trim session identifiers") {
        let properties = AnalyticsReporter.defaultProperties(
            distinctID: "anonymous-device",
            sessionID: "  session-1  ",
            infoDictionary: [:],
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )

        assertEqual(properties["session_id"], "session-1", "session identifiers should be trimmed before analytics capture")
    }

    runSuite("AnalyticsReporter default properties omit blank session identifiers") {
        let properties = AnalyticsReporter.defaultProperties(
            distinctID: "anonymous-device",
            sessionID: "   ",
            infoDictionary: [:],
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )

        assertNil(properties["session_id"], "blank session identifiers should not be sent as analytics metadata")
    }

    runSuite("AnalyticsReporter default properties cap long session identifiers") {
        let longSessionID = String(repeating: "session-fragment-", count: 8)
        let properties = AnalyticsReporter.defaultProperties(
            distinctID: "anonymous-device",
            sessionID: longSessionID,
            infoDictionary: [:],
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )

        let sessionID = properties["session_id"] ?? ""
        assertTrue(sessionID.count <= 83, "session identifiers should honor the analytics value cap")
        assertTrue(sessionID.hasSuffix("..."), "capped session identifiers should keep the truncation marker")
    }

    runSuite("AnalyticsReporter wordCountBucket keeps tiny captures coarse") {
        assertEqual(
            AnalyticsReporter.wordCountBucket(5),
            "lt_10",
            "tiny dictations and meetings should stay in the smallest coarse bucket"
        )
    }

    runSuite("AnalyticsReporter wordCountBucket switches buckets at exact boundaries") {
        assertEqual(AnalyticsReporter.wordCountBucket(10), "10_49", "ten words should enter the next bucket")
        assertEqual(AnalyticsReporter.wordCountBucket(50), "50_149", "fifty words should enter the midrange bucket")
        assertEqual(AnalyticsReporter.wordCountBucket(150), "150_299", "one hundred fifty words should enter the long-capture bucket")
    }

    runSuite("AnalyticsReporter wordCountBucket keeps upper edges in their current bucket") {
        assertEqual(AnalyticsReporter.wordCountBucket(49), "10_49", "forty-nine words should stay below the midrange bucket")
        assertEqual(AnalyticsReporter.wordCountBucket(149), "50_149", "one hundred forty-nine words should stay in the midrange bucket")
        assertEqual(AnalyticsReporter.wordCountBucket(299), "150_299", "two hundred ninety-nine words should stay below the capped bucket")
    }

    runSuite("AnalyticsReporter wordCountBucket caps long transcripts") {
        assertEqual(
            AnalyticsReporter.wordCountBucket(300),
            "300_plus",
            "three hundred or more words should be bucketed instead of exposing raw length"
        )
        assertEqual(
            AnalyticsReporter.wordCountBucket(5_000),
            "300_plus",
            "large transcripts should stay in the same coarse analytics bucket"
        )
    }

    runSuite("AnalyticsReporter wordCountBucket treats invalid negative counts as tiny") {
        assertEqual(
            AnalyticsReporter.wordCountBucket(-4),
            "lt_10",
            "invalid negative word counts should fail closed to the smallest bucket"
        )
    }

    runSuite("AnalyticsReporter countBucket keeps zero start attempts explicit") {
        assertEqual(
            AnalyticsReporter.countBucket(0),
            "0",
            "start-failure telemetry should preserve that no recording attempt ran"
        )
    }

    runSuite("AnalyticsReporter countBucket preserves a single start attempt") {
        assertEqual(
            AnalyticsReporter.countBucket(1),
            "1",
            "one failed recording attempt should stay distinguishable from retry loops"
        )
    }

    runSuite("AnalyticsReporter countBucket groups midrange retry attempts") {
        assertEqual(AnalyticsReporter.countBucket(2), "2_3", "two attempts should enter the first retry bucket")
        assertEqual(AnalyticsReporter.countBucket(3), "2_3", "three attempts should stay in the first retry bucket")
        assertEqual(AnalyticsReporter.countBucket(4), "4_9", "four attempts should enter the repeated retry bucket")
        assertEqual(AnalyticsReporter.countBucket(9), "4_9", "nine attempts should remain below the high retry bucket")
    }

    runSuite("AnalyticsReporter countBucket caps unexpected retry spikes") {
        assertEqual(
            AnalyticsReporter.countBucket(10),
            "10_plus",
            "ten or more failed starts should be bucketed instead of exposing raw counts"
        )
        assertEqual(
            AnalyticsReporter.countBucket(37),
            "10_plus",
            "large retry spikes should stay privacy-safe and dashboard-stable"
        )
    }

    runSuite("AnalyticsReporter queueDepthBucket keeps empty meeting queues explicit") {
        assertEqual(
            AnalyticsReporter.queueDepthBucket(0),
            "0",
            "empty meeting queues should stay distinguishable from queued work"
        )
    }

    runSuite("AnalyticsReporter queueDepthBucket preserves a single queued job") {
        assertEqual(
            AnalyticsReporter.queueDepthBucket(1),
            "1",
            "one queued meeting job should stay visible as a single-job backlog"
        )
    }

    runSuite("AnalyticsReporter queueDepthBucket groups small meeting backlogs") {
        assertEqual(AnalyticsReporter.queueDepthBucket(2), "2_3", "two queued meeting jobs should enter the small backlog bucket")
        assertEqual(AnalyticsReporter.queueDepthBucket(3), "2_3", "three queued meeting jobs should stay in the small backlog bucket")
    }

    runSuite("AnalyticsReporter queueDepthBucket caps larger meeting backlogs") {
        assertEqual(
            AnalyticsReporter.queueDepthBucket(4),
            "4_plus",
            "four or more queued meeting jobs should be bucketed instead of exposing raw depth"
        )
        assertEqual(
            AnalyticsReporter.queueDepthBucket(21),
            "4_plus",
            "large queued meeting backlogs should stay coarse for analytics"
        )
    }

    runSuite("AnalyticsReporter queueDepthBucket treats invalid negative depths as empty") {
        assertEqual(
            AnalyticsReporter.queueDepthBucket(-3),
            "0",
            "invalid negative depths should fail closed to the empty queue bucket"
        )
    }

    runSuite("AnalyticsReporter durationBucket keeps short captures coarse") {
        assertEqual(
            AnalyticsReporter.durationBucket(seconds: 5),
            "lt_10s",
            "short dictation and meeting durations should stay in the shortest coarse bucket"
        )
    }

    runSuite("AnalyticsReporter durationBucket switches buckets at second boundaries") {
        assertEqual(AnalyticsReporter.durationBucket(seconds: 10), "10_29s", "ten seconds should enter the next bucket")
        assertEqual(AnalyticsReporter.durationBucket(seconds: 30), "30_119s", "thirty seconds should enter the next bucket")
        assertEqual(AnalyticsReporter.durationBucket(seconds: 120), "2_9m", "two minutes should enter the minutes bucket")
    }

    runSuite("AnalyticsReporter durationBucket keeps upper edges in their current bucket") {
        assertEqual(AnalyticsReporter.durationBucket(seconds: 29.9), "10_29s", "values below thirty seconds should stay in the second bucket")
        assertEqual(AnalyticsReporter.durationBucket(seconds: 119.9), "30_119s", "values below two minutes should stay in the midrange bucket")
        assertEqual(AnalyticsReporter.durationBucket(seconds: 599.9), "2_9m", "values below ten minutes should stay in the short meeting bucket")
    }

    runSuite("AnalyticsReporter durationBucket caps long sessions") {
        assertEqual(
            AnalyticsReporter.durationBucket(seconds: 1800),
            "30m_plus",
            "thirty minutes or more should stay bucketed instead of exposing raw duration"
        )
        assertEqual(
            AnalyticsReporter.durationBucket(seconds: 7200),
            "30m_plus",
            "multi-hour sessions should stay in the same coarse analytics bucket"
        )
    }

    runSuite("AnalyticsReporter durationBucket treats invalid negative durations as short") {
        assertEqual(
            AnalyticsReporter.durationBucket(seconds: -1),
            "lt_10s",
            "invalid negative durations should fail closed to the shortest duration bucket"
        )
    }

    runSuite("AnalyticsReporter latencyBucket keeps sub-second stop timings visible") {
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 0), "lt_100ms", "instant timings should stay in the first latency bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 99), "lt_100ms", "values below one hundred ms should stay in the first latency bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 100), "100_249ms", "one hundred ms should enter the next bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 250), "250_499ms", "two hundred fifty ms should enter the next bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 500), "500_999ms", "five hundred ms should enter the next bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 1_000), "1_2s", "one second should enter the short seconds bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 2_000), "2_5s", "two seconds should enter the slow stop bucket")
        assertEqual(AnalyticsReporter.latencyBucket(milliseconds: 5_000), "5s_plus", "five seconds or more should stay capped")
    }

    runSuite("AnalyticsReporter latencyBucket treats invalid negative timings as fast") {
        assertEqual(
            AnalyticsReporter.latencyBucket(milliseconds: -1),
            "lt_100ms",
            "invalid negative timings should fail closed to the smallest latency bucket"
        )
    }

    runSuite("A request left over from an earlier reporter never takes the next fixture's scripted response") {
        // An earlier suite's request can reach the fake transport late, after
        // the next fixture scripted its responses. It must not eat them.
        let earlier = makeAnalyticsReporterFixture(responses: [])
        defer { earlier.cleanup() }
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure])
        defer { fixture.cleanup() }

        earlier.reporter.trackEvent("app_launched")
        assertTrue(
            waitUntil {
                earlier.reporter.persistPendingCapturesNow()
                return loadBufferedAnalyticsCaptures(from: earlier.bufferURL).first?.attemptCount == 1
            },
            "the earlier reporter's late request was answered"
        )

        fixture.reporter.trackEvent("app_launched")
        assertTrue(
            waitUntil {
                fixture.reporter.persistPendingCapturesNow()
                return loadBufferedAnalyticsCaptures(from: fixture.bufferURL).first?.attemptCount == 1
            },
            "the current fixture still gets its scripted network failure"
        )
        assertEqual(AnalyticsReporterTestURLProtocol.requestCount(), 1, "only the current fixture's request is counted")
    }

    runSuite("AnalyticsReporter persists only sanitized allowlisted retry records") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure])
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent(
            "dictation_completed",
            properties: [
                "trigger": "hotkey",
                "duration_bucket": "30_119s",
                "word_count_bucket": "50_149",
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
        assertEqual(captures.first?.event, "dictation_completed", "buffer should persist the reviewed event name")
        assertEqual(captures.first?.properties["trigger"], "hotkey", "allowlisted properties should survive persistence")
        assertEqual(captures.first?.properties["duration_bucket"], "30_119s", "allowlisted buckets should survive persistence")
        assertNil(captures.first?.properties["audio_path"], "audio paths should never be persisted")
        assertNil(captures.first?.properties["meeting_title"], "meeting titles should never be persisted")
        assertNil(captures.first?.properties["speaker_name"], "speaker names should never be persisted")
        assertNil(captures.first?.properties["transcript_text"], "transcript text should never be persisted")

        let diskJSON = readStringIfPresent(fixture.bufferURL) ?? ""
        assertFalse(diskJSON.contains("test-api-key"), "retry buffer must not persist the PostHog API key")
        assertFalse(diskJSON.contains("posthog.example.com"), "retry buffer must not persist the PostHog host")
        assertFalse(diskJSON.contains("api_key"), "retry buffer must not persist capture request secrets")
        assertFalse(diskJSON.contains("Content-Type"), "retry buffer must not persist HTTP headers")
        assertFalse(diskJSON.contains("/Users/jane/private.wav"), "retry buffer must not persist raw local paths")
        assertFalse(diskJSON.contains("Secret roadmap"), "retry buffer must not persist raw titles")
        assertFalse(diskJSON.contains("private words"), "retry buffer must not persist transcript text")
    }

    runSuite("AnalyticsReporter retries transient failures and deletes after success") {
        let fixture = makeAnalyticsReporterFixture(
            responses: [.status(503), .status(200)],
            retryDelay: { _ in 0 }
        )
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("app_launched")

        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 && loadBufferedAnalyticsCaptures(from: fixture.bufferURL).first?.attemptCount == 1 },
            "5xx delivery should leave the capture ready for retry"
        )

        fixture.reporter.flushPendingCapturesForTesting()

        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 2 && !FileManager.default.fileExists(atPath: fixture.bufferURL.path) },
            "successful retry should delete the persisted capture"
        )
        let payloads = AnalyticsReporterTestURLProtocol.wirePayloads()
        assertEqual(payloads.count, 2, "both transport attempts were recorded")
        assertNotNil(payloads.first?["uuid"] as? String, "capture provides PostHog's top-level UUID")
        assertEqual(payloads.first?["uuid"] as? String, payloads.last?["uuid"] as? String, "retries preserve the dedup UUID")
        assertEqual(payloads.first?["timestamp"] as? String, payloads.last?["timestamp"] as? String, "retries preserve occurrence time")
    }

    runSuite("AnalyticsReporter drops non-429 4xx responses and retains 429 responses") {
        let badRequest = makeAnalyticsReporterFixture(responses: [.status(400)])
        defer { badRequest.cleanup() }

        badRequest.reporter.trackEvent("app_launched")

        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 && !FileManager.default.fileExists(atPath: badRequest.bufferURL.path) },
            "400 responses should drop the persisted capture"
        )

        let retryAfter429 = makeAnalyticsReporterFixture(
            responses: [.status(429)],
            now: Date(timeIntervalSince1970: 1_000),
            retryDelay: { _ in 30 }
        )
        defer { retryAfter429.cleanup() }

        retryAfter429.reporter.trackEvent("app_launched")

        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 && loadBufferedAnalyticsCaptures(from: retryAfter429.bufferURL).first?.attemptCount == 1 },
            "429 responses should retain the capture"
        )

        let captures = loadBufferedAnalyticsCaptures(from: retryAfter429.bufferURL)
        assertEqual(captures.count, 1, "429 capture should stay buffered")
        assertEqual(captures.first?.nextRetryAt, Optional(1_030.0), "429 capture should honor retry backoff")

        retryAfter429.reporter.flushPendingCapturesForTesting()
        Thread.sleep(forTimeInterval: 0.05)
        assertEqual(AnalyticsReporterTestURLProtocol.requestCount(), 1, "backoff should prevent an immediate retry")
    }

    runSuite("AnalyticsReporter sends nothing during the launch hold, then sends what it buffered") {
        let clock = AnalyticsTestClock(Date(timeIntervalSince1970: 1_000))
        let uptime = AnalyticsTestClock(Date(timeIntervalSince1970: 50))
        let fixture = makeAnalyticsReporterFixture(
            responses: [.status(200), .status(200)],
            clock: { clock.now },
            holdsSendsFor: 300,
            uptime: { uptime.now.timeIntervalSince1970 }
        )
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("app_launched")
        fixture.reporter.trackEvent("app_active_day")
        fixture.reporter.persistPendingCapturesNow()
        fixture.reporter.flushPendingCapturesForTesting()
        fixture.reporter.persistPendingCapturesNow()
        assertEqual(fixture.reporter.submittedCaptureCountForTesting(), 0, "nothing is handed to the transport during the launch hold")
        assertEqual(AnalyticsReporterTestURLProtocol.requestCount(), 0, "nothing goes out during the launch hold")
        assertEqual(loadBufferedAnalyticsCaptures(from: fixture.bufferURL).count, 2, "held events wait in the buffer")

        // A wall-clock jump doesn't end the hold; only elapsed uptime does.
        clock.now = Date(timeIntervalSince1970: 90_000)
        fixture.reporter.flushPendingCapturesForTesting()
        fixture.reporter.persistPendingCapturesNow()
        assertEqual(fixture.reporter.submittedCaptureCountForTesting(), 0, "a wall-clock jump keeps the hold")

        clock.now = Date(timeIntervalSince1970: 1_301)
        uptime.now = Date(timeIntervalSince1970: 351)
        fixture.reporter.flushPendingCapturesForTesting()
        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 2 },
            "both held events go out once the hold ends"
        )
    }

    runSuite("AnalyticsReporter sends held events on its own when the hold ends") {
        let fixture = makeAnalyticsReporterFixture(
            responses: [.status(200)],
            holdsSendsFor: 0.2
        )
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("app_launched")
        assertTrue(
            waitUntil(timeout: 5) { AnalyticsReporterTestURLProtocol.requestCount() == 1 },
            "the reporter's own wake-up sends the held event, with no manual flush"
        )
    }

    runSuite("AnalyticsReporter cancels requests still in flight when analytics is turned off") {
        let fixture = makeAnalyticsReporterFixture(responses: [.hang], observePreferenceChanges: true)
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("app_launched")
        assertTrue(waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 }, "the request is in flight")
        AnalyticsPreferences.setEnabled(false, userDefaults: fixture.userDefaults)
        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.stoppedCount() == 1 },
            "opting out cancels the stuck request instead of letting it finish later"
        )
    }

    runSuite("AnalyticsReporter flushes persisted launch captures on reporter initialization") {
        let fixture = makeAnalyticsReporterFixture(responses: [.status(200)], autostart: false)
        defer { fixture.cleanup() }

        fixture.store.save([
            makePendingAnalyticsCapture(event: "app_launched", enqueuedAt: 1_000),
        ], now: Date(timeIntervalSince1970: 1_000))

        fixture.start()

        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 && !FileManager.default.fileExists(atPath: fixture.bufferURL.path) },
            "reporter startup should flush pending launch captures"
        )
    }

    runSuite("AnalyticsReporter opt-out wipes the retry buffer and prevents delivery") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure], observePreferenceChanges: true, includeUsageStore: true)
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

        assertTrue(waitUntil { fixture.userDefaults.data(forKey: UsageHealthStore.storageKey) == nil }, "opt-out clears ledger without recursive defaults deadlock")
        fixture.reporter.trackEvent("app_launched")

        assertTrue(
            waitUntil { !FileManager.default.fileExists(atPath: fixture.bufferURL.path) },
            "analytics opt-out should delete the retry file"
        )
        assertEqual(AnalyticsReporterTestURLProtocol.requestCount(), 1, "opt-out should prevent new delivery attempts")
    }

    runSuite("AnalyticsReporter clears once on opt-out and skips buffer work until analytics is back on") {
        let enabled = Mutex(false)
        let fixture = makeAnalyticsReporterFixture(
            responses: [.networkFailure, .networkFailure],
            analyticsEnabled: { enabled.withLock { $0 } }
        )
        defer { fixture.cleanup() }

        // Starting opted out already cleared. Anything found later was not
        // written by this reporter, so an opted-out event leaves it alone.
        try? Data("sentinel".utf8).write(to: fixture.bufferURL)
        fixture.reporter.trackEvent("app_launched")
        assertTrue(FileManager.default.fileExists(atPath: fixture.bufferURL.path), "an opted-out event after the clear does no file work")

        enabled.withLock { $0 = true }
        fixture.reporter.trackEvent("app_launched")
        assertTrue(
            waitUntil { loadBufferedAnalyticsCaptures(from: fixture.bufferURL).count == 1 },
            "an opted-in event is buffered"
        )

        enabled.withLock { $0 = false }
        fixture.reporter.trackEvent("app_launched")
        assertTrue(
            waitUntil { !FileManager.default.fileExists(atPath: fixture.bufferURL.path) },
            "the first event after a new opt-out clears the buffer again"
        )
    }

    runSuite("AnalyticsReporter buffers events in memory and persists synchronously on demand") {
        let fixture = makeAnalyticsReporterFixture(
            responses: [.networkFailure],
            persistDebounceInterval: 60
        )
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("app_launched")

        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 },
            "tracked capture should be delivered without waiting for a disk persist"
        )
        assertFalse(
            FileManager.default.fileExists(atPath: fixture.bufferURL.path),
            "buffer writes should be debounced instead of hitting disk once per tracked event"
        )

        fixture.reporter.persistPendingCapturesNow()

        let captures = loadBufferedAnalyticsCaptures(from: fixture.bufferURL)
        assertEqual(captures.count, 1, "synchronous persist should flush the in-memory buffer to disk")
        assertEqual(captures.first?.event, "app_launched", "persisted capture should match the tracked event")
    }

    runSuite("AnalyticsReporter refuses non-HTTPS PostHog hosts before buffering") {
        let fixture = makeAnalyticsReporterFixture(
            responses: [.status(200)],
            captureHost: "http://posthog.example.com"
        )
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("app_launched")

        assertEqual(AnalyticsReporterTestURLProtocol.requestCount(), 0, "non-HTTPS hosts should not be contacted")
        assertFalse(FileManager.default.fileExists(atPath: fixture.bufferURL.path), "non-HTTPS hosts should not create retry records")
    }

    runSuite("AnalyticsDeliveryBufferStore never evicts app_first_launch for newer events") {
        let fixture = makeAnalyticsReporterFixture(responses: [], autostart: false)
        defer { fixture.cleanup() }

        let store = AnalyticsDeliveryBufferStore(fileURL: fixture.bufferURL)
        let firstLaunch = makePendingAnalyticsCapture(id: "first-launch", event: "app_first_launch", enqueuedAt: 100)
        let newer = (0..<120).map { index in
            makePendingAnalyticsCapture(id: "event-\(index)", event: "dictation_completed", enqueuedAt: TimeInterval(101 + index))
        }
        let capped = store.cappedRecords([firstLaunch] + newer, now: Date(timeIntervalSince1970: 300))
        assertTrue(capped.count <= 100, "the cap still holds")
        assertTrue(capped.contains { $0.id == "first-launch" }, "the one-shot first-launch event survives the cap")
        assertFalse(capped.contains { $0.id == "event-0" }, "the oldest ordinary event yields instead")

        let weeksLater = Date(timeIntervalSince1970: 100 + 30 * 86_400)
        let aged = store.cappedRecords([firstLaunch, makePendingAnalyticsCapture(id: "old", event: "dictation_completed", enqueuedAt: 100)], now: weeksLater)
        assertEqual(aged.map(\.id), ["first-launch"], "first-launch outlives the TTL that expires ordinary events")
    }

    runSuite("AnalyticsDeliveryBufferStore caps records, expires stale captures, and recovers from corrupt JSON") {
        let fixture = makeAnalyticsReporterFixture(responses: [], autostart: false)
        defer { fixture.cleanup() }

        let defaultStore = AnalyticsDeliveryBufferStore(fileURL: fixture.bufferURL)
        let records = (0..<105).map { index in
            makePendingAnalyticsCapture(id: "capture-\(index)", enqueuedAt: TimeInterval(index))
        }
        defaultStore.save(records, now: Date(timeIntervalSince1970: 200))

        let capped = defaultStore.load(now: Date(timeIntervalSince1970: 200))
        assertEqual(capped.count, 100, "buffer should cap persisted captures near one hundred records")
        assertEqual(capped.first?.id, "capture-5", "record cap should drop the oldest captures first")

        let tinyStore = AnalyticsDeliveryBufferStore(
            fileURL: fixture.bufferURL,
            maxRecordCount: 100,
            maxFileBytes: 1_200,
            ttl: AnalyticsDeliveryBufferStore.defaultTTL
        )
        tinyStore.save(records, now: Date(timeIntervalSince1970: 200))
        let byteCapped = tinyStore.load(now: Date(timeIntervalSince1970: 200))
        assertTrue(byteCapped.count < 100, "byte cap should drop old records until the JSON file is small")
        assertTrue((try? Data(contentsOf: fixture.bufferURL).count) ?? Int.max <= 1_200, "retry file should stay under the configured byte cap")

        let ttlStore = AnalyticsDeliveryBufferStore(
            fileURL: fixture.bufferURL,
            maxRecordCount: 100,
            maxFileBytes: AnalyticsDeliveryBufferStore.defaultMaxFileBytes,
            ttl: 10
        )
        ttlStore.save([
            makePendingAnalyticsCapture(id: "old", enqueuedAt: 1_000),
            makePendingAnalyticsCapture(id: "fresh", enqueuedAt: 1_016),
        ], now: Date(timeIntervalSince1970: 1_020))
        let ttlCaptures = ttlStore.load(now: Date(timeIntervalSince1970: 1_020))
        assertEqual(ttlCaptures.map(\.id), ["fresh"], "TTL should drop records older than one day in production")

        let day: TimeInterval = 24 * 60 * 60
        let digest = makePendingAnalyticsCapture(id: "daily-rollup", event: "usage_digest", enqueuedAt: 1_000)
        let burst = (0..<150).map { makePendingAnalyticsCapture(id: "burst-\($0)", enqueuedAt: 1_000 + 2 * day) }
        defaultStore.save([digest] + burst, now: Date(timeIntervalSince1970: 1_000 + 2 * day))
        let offline = defaultStore.load(now: Date(timeIntervalSince1970: 1_000 + 2 * day))
        assertTrue(offline.contains { $0.id == digest.id }, "daily digest survives 48 hours offline and lifecycle count pressure")
        assertTrue(offline.count <= 100, "reserved digest still respects the total count bound")
        tinyStore.save([digest] + burst, now: Date(timeIntervalSince1970: 1_000 + 2 * day))
        assertTrue(tinyStore.load(now: Date(timeIntervalSince1970: 1_000 + 2 * day)).contains { $0.id == digest.id }, "byte pressure discards ordinary events before a digest")
        assertTrue((try? Data(contentsOf: fixture.bufferURL).count) ?? Int.max <= 1_200, "reserved digest respects total bytes")
        assertFalse(defaultStore.cappedRecords([digest], now: Date(timeIntervalSince1970: 1_000 + 15 * day)).contains { $0.id == digest.id }, "digest retention remains bounded at 14 days")

        try? Data("not-json".utf8).write(to: fixture.bufferURL, options: [.atomic])
        assertEqual(defaultStore.load().count, 0, "corrupt retry files should recover as an empty buffer")
        assertFalse(FileManager.default.fileExists(atPath: fixture.bufferURL.path), "corrupt retry files should be deleted")
    }
}

private final class AnalyticsReporterFixture {
    let directory: URL
    let bufferURL: URL
    let store: AnalyticsDeliveryBufferStore
    let userDefaults: UserDefaults
    private let makeReporter: () -> AnalyticsReporter
    private let suiteName: String
    private var startedReporter: AnalyticsReporter?

    var reporter: AnalyticsReporter {
        if let startedReporter {
            return startedReporter
        }
        let reporter = makeReporter()
        startedReporter = reporter
        return reporter
    }

    init(
        directory: URL,
        bufferURL: URL,
        store: AnalyticsDeliveryBufferStore,
        userDefaults: UserDefaults,
        suiteName: String,
        makeReporter: @escaping () -> AnalyticsReporter,
        startedReporter: AnalyticsReporter? = nil
    ) {
        self.directory = directory
        self.bufferURL = bufferURL
        self.store = store
        self.userDefaults = userDefaults
        self.suiteName = suiteName
        self.makeReporter = makeReporter
        self.startedReporter = startedReporter
    }

    func start() {
        _ = reporter
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
        userDefaults.removePersistentDomain(forName: suiteName)
    }
}

private enum AnalyticsReporterTestResponse {
    case status(Int)
    case networkFailure
    /// Never answers, like a request stuck connecting.
    case hang
}

private final class AnalyticsTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private func makeAnalyticsReporterFixture(
    responses: [AnalyticsReporterTestResponse],
    captureHost: String = "https://posthog.example.com",
    now: Date = Date(timeIntervalSince1970: 2_000),
    retryDelay: @escaping (Int) -> TimeInterval = { _ in 1 },
    persistDebounceInterval: TimeInterval = 0.05,
    analyticsEnabled: (() -> Bool)? = nil,
    observePreferenceChanges: Bool = false,
    autostart: Bool = true,
    includeUsageStore: Bool = false,
    clock: (() -> Date)? = nil,
    holdsSendsFor: TimeInterval? = nil,
    uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    runDailyTasks: @escaping () -> Bool = { false },
    followUpTickInterval: TimeInterval = 60,
    maxFollowUpTicks: Int = AnalyticsReporter.defaultMaxFollowUpTicks
) -> AnalyticsReporterFixture {
    // Each fixture posts to its own path, so a request an earlier reporter
    // starts late can't take this fixture's scripted responses or counts.
    let route = "fixture-\(UUID().uuidString)"
    AnalyticsReporterTestURLProtocol.reset(responses: responses, route: route)

    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("AnalyticsReporterTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let bufferURL = directory.appendingPathComponent(AnalyticsDeliveryBufferStore.fileName)
    let store = AnalyticsDeliveryBufferStore(fileURL: bufferURL)
    let suiteName = "AnalyticsReporterTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)

    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AnalyticsReporterTestURLProtocol.self]
    let session = URLSession(configuration: configuration)

    let fixture = AnalyticsReporterFixture(
        directory: directory,
        bufferURL: bufferURL,
        store: store,
        userDefaults: defaults,
        suiteName: suiteName,
        makeReporter: {
            AnalyticsReporter(
                apiKey: "test-api-key",
                captureHost: captureHost + "/" + route,
                session: session,
                bufferStore: store,
                userDefaults: defaults,
                currentDate: clock ?? { now },
                retryDelay: retryDelay,
                persistDebounceInterval: persistDebounceInterval,
                analyticsEnabled: analyticsEnabled,
                observePreferenceChanges: observePreferenceChanges,
                usageStore: includeUsageStore ? UsageHealthStore(userDefaults: defaults) : nil,
                holdsSendsFor: holdsSendsFor,
                uptime: uptime,
                runDailyTasks: runDailyTasks,
                followUpTickInterval: followUpTickInterval,
                maxFollowUpTicks: maxFollowUpTicks
            )
        }
    )

    if autostart {
        fixture.start()
    }

    return fixture
}

private func makePendingAnalyticsCapture(
    id: String = UUID().uuidString,
    event: String = "app_launched",
    enqueuedAt: TimeInterval = 1_000,
    nextRetryAt: TimeInterval? = nil
) -> PendingAnalyticsCapture {
    PendingAnalyticsCapture(
        id: id,
        event: event,
        distinctID: "anonymous-device",
        timestamp: "2026-06-20T12:00:00Z",
        enqueuedAt: enqueuedAt,
        attemptCount: 0,
        nextRetryAt: nextRetryAt,
        properties: [
            "distinct_id": "anonymous-device",
            "app_version": "1.0",
            "build_version": "1",
            "build_channel": "test",
            "build_revision": "abc123",
            "os_major": "26",
            "session_id": "session-1",
        ]
    )
}

private struct AnalyticsReporterTestBufferFile: Decodable {
    let version: Int
    let records: [PendingAnalyticsCapture]
}

private func loadBufferedAnalyticsCaptures(from url: URL) -> [PendingAnalyticsCapture] {
    guard let data = try? Data(contentsOf: url),
          let file = try? JSONDecoder().decode(AnalyticsReporterTestBufferFile.self, from: data) else {
        return []
    }
    return file.records
}

private func readStringIfPresent(_ url: URL) -> String? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return String(data: data, encoding: .utf8)
}

// Only a ceiling for a broken run; a passing wait returns as soon as the
// condition holds, so the margin is wide for a busy Mac.
private func waitUntil(timeout: TimeInterval = 10, condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

private final class AnalyticsReporterTestURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [AnalyticsReporterTestResponse] = []
    private static var requests: [URLRequest] = []
    private static var payloads: [[String: Any]] = []
    private static var stopped = 0
    /// Path segment of the newest fixture; requests without it are strays.
    private static var activeRoute: String?
    /// The fixture route this request was recorded under; nil for a stray.
    private var recordedRoute: String?

    static func stoppedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    static func wirePayloads() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return payloads
    }

    static func reset(responses: [AnalyticsReporterTestResponse], route: String) {
        lock.lock()
        self.activeRoute = route
        self.responses = responses
        self.requests = []
        self.payloads = []
        self.stopped = 0
        lock.unlock()
    }

    static func requestCount() -> Int {
        lock.lock()
        let count = requests.count
        lock.unlock()
        return count
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let recorded = Self.nextResponse(recording: request) else {
            // A leftover request from an earlier fixture: fail it without
            // touching the current fixture's script or counts.
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        recordedRoute = recorded.route
        switch recorded.response {
        case .networkFailure:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .hang:
            break
        case .status(let status):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        Self.lock.lock()
        // A hung request from an earlier fixture that times out later
        // doesn't count as this fixture's cancel.
        if let recordedRoute, recordedRoute == Self.activeRoute {
            Self.stopped += 1
        }
        Self.lock.unlock()
    }

    private static func nextResponse(recording request: URLRequest) -> (response: AnalyticsReporterTestResponse, route: String)? {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count > 0 else { break }
                body.append(contentsOf: bytes.prefix(count))
            }
            stream.close()
        }
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        lock.lock()
        guard let activeRoute, request.url?.path.contains(activeRoute) == true else {
            lock.unlock()
            return nil
        }
        requests.append(request)
        payloads.append(payload)
        let response: AnalyticsReporterTestResponse = responses.isEmpty ? .status(200) : responses.removeFirst()
        lock.unlock()
        return (response, activeRoute)
    }
}
