import Synchronization
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

func testMeetingSourceAppIcon() async {
    await runSuite("A saved call app can fall back to a generic icon; legacy rows stay blank") {
        let lookups = Mutex<[String]>([])
        let cache = MeetingSourceAppIconCache { bundleID in
            lookups.withLock { $0.append(bundleID) }
            return nil
        }

        let legacy = await cache.icon(for: nil)
        assertNil(legacy, "missing metadata leaves the row blank")
        let anonymousBrowser = await cache.icon(for: TranscriptFrontmatter.browserCallSourceApp)
        let uninstalled = await cache.icon(for: "com.example.MissingCallApp")
        let secondRow = await cache.icon(for: "com.example.MissingCallApp")
        for icon in [anonymousBrowser, uninstalled, secondRow] {
            guard case .genericCall? = icon else {
                assertTrue(false, "browser without attribution or app unavailable should show a video icon")
                continue
            }
        }
        assertEqual(lookups.withLock { $0 }, ["com.example.MissingCallApp"], "only the actual bundle needs lookup")
    }
}
