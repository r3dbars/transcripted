import Foundation
import XCTest
@testable import TranscriptedCaptureKit

/// Promises of the shared dictionary rules (synced with the app):
/// - a merge only appends, keeps existing lines byte for byte, and classifies
///   words with the same matching transcription uses;
/// - a merge that would break either format limit saves nothing;
/// - staged requests hold exactly the checked rules, repeat as one request,
///   expire after 7 days, and anything malformed is dropped;
/// - the lock fails closed;
/// - the CLI path writes and reads back; the MCP path never writes.
final class CustomDictionaryStoreTests: XCTestCase {
    private var domain: String!
    private var support: URL!

    override func setUp() {
        domain = "test.transcripted.kit-dictionary.\(UUID().uuidString.prefix(8).lowercased())"
        support = FileManager.default.temporaryDirectory.appendingPathComponent("kit-dictionary-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: support)
    }

    private func location() throws -> CustomDictionaryLocation {
        try XCTUnwrap(CustomDictionaryLocation(domain: domain, supportFolder: support))
    }

    private func saved() -> String? {
        CFPreferencesAppSynchronize(domain as CFString)
        return UserDefaults(suiteName: domain)?.string(forKey: CustomDictionaryFormat.preferenceKey)
    }

    // MARK: Merge

    func testAMergeOnlyAppendsAndParsesBackToTheNewRules() {
        let existing = "• Acme\npost  hog => PostHog\nokay ours = OKRs\n"
        let plan = CustomDictionaryMergePlan(
            requested: [
                CustomDictionaryEntry(spoken: "Kubernetes", replacement: "Kubernetes"),
                CustomDictionaryEntry(spoken: "tilled line", replacement: "Tilde Line"),
                CustomDictionaryEntry(spoken: "Post Hog", replacement: "PostHog"),
                CustomDictionaryEntry(spoken: "okay ours", replacement: "OKR"),
            ],
            existingRaw: existing
        )
        XCTAssertEqual(plan.outcomes.map(\.kind), [.added, .added, .alreadyPresent, .conflict])
        XCTAssertEqual(plan.updatedRaw, existing + "Kubernetes\ntilled line -> Tilde Line")
        let parsed = CustomDictionaryFormat.entries(from: plan.updatedRaw ?? "")
        XCTAssertTrue(parsed.contains(CustomDictionaryEntry(spoken: "tilled line", replacement: "Tilde Line")))
    }

    func testEquivalenceFollowsTranscriptionMatching() {
        XCTAssertTrue(CustomDictionaryFormat.isEquivalentHeard("Groß", "GROSS"))
        XCTAssertTrue(CustomDictionaryFormat.isEquivalentHeard("post  hog", "Post Hog"))
        XCTAssertFalse(CustomDictionaryFormat.isEquivalentHeard("post hog", "post hogs"))
        let plan = CustomDictionaryMergePlan(
            requested: [CustomDictionaryEntry(spoken: "Gross", replacement: "New")],
            existingRaw: "Groß -> Existing"
        )
        XCTAssertEqual(plan.outcomes.map(\.kind), [.conflict])
        XCTAssertNil(plan.updatedRaw)
    }

    func testAMergeThatBreaksEitherLimitSavesNothing() {
        let full = (1...200).map { "Word\($0)" }.joined(separator: "\n")
        let byCount = CustomDictionaryMergePlan(requested: [CustomDictionaryEntry(spoken: "Extra", replacement: "Extra")], existingRaw: full)
        XCTAssertNil(byCount.updatedRaw)
        XCTAssertTrue(byCount.capacityProblem?.contains("200 of 200") == true)

        let long = (1...150).map { "Word\($0)\(String(repeating: "x", count: 70))" }.joined(separator: "\n")
        let many = (1...20).map { CustomDictionaryEntry(spoken: "Term\($0)\(String(repeating: "y", count: 50))", replacement: "Term\($0)\(String(repeating: "y", count: 50))") }
        let byLength = CustomDictionaryMergePlan(requested: many, existingRaw: long)
        XCTAssertNil(byLength.updatedRaw)
        XCTAssertTrue(byLength.capacityProblem?.contains("character limit") == true)
    }

    // MARK: Requests

    func testStagedRequestsHoldTheCheckedRulesAndRepeatAsOne() throws {
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        let rules = [CustomDictionaryEntry(spoken: "post hog", replacement: "PostHog")]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try CustomDictionaryRequestInbox.stage(rules, in: inbox, now: now)
        let second = try CustomDictionaryRequestInbox.stage(rules, in: inbox, now: now.addingTimeInterval(60))
        XCTAssertEqual(first, second)
        XCTAssertEqual(CustomDictionaryRequestInbox.pending(in: inbox, now: now).map(\.entries), [rules])

        let attributes = try FileManager.default.attributesOfItem(atPath: inbox.appendingPathComponent("\(first).json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        XCTAssertTrue(CustomDictionaryRequestInbox.pending(in: inbox, now: now.addingTimeInterval(7 * 86_400 + 1)).isEmpty, "a week later it has expired")
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("\(first).json").path), "and is gone")
    }

    func testMalformedOrSmuggledRequestsAreDropped() throws {
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let smuggled = #"{"version":1,"id":"\#(id)","createdAt":1800000000,"rules":[{"heard":"the","term":"THE"}]}"#
        try Data(smuggled.utf8).write(to: inbox.appendingPathComponent("\(id).json"))
        try Data("not json".utf8).write(to: inbox.appendingPathComponent("\(UUID().uuidString).json"))
        let now = Date(timeIntervalSince1970: 1_800_003_600)
        XCTAssertTrue(CustomDictionaryRequestInbox.pending(in: inbox, now: now).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])
    }

    func testTooManyWaitingRequestsAreRefused() throws {
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        for index in 0..<CustomDictionaryRequestInbox.maxPending {
            _ = try CustomDictionaryRequestInbox.stage([CustomDictionaryEntry(spoken: "Term\(index)", replacement: "Term\(index)")], in: inbox)
        }
        XCTAssertThrowsError(try CustomDictionaryRequestInbox.stage([CustomDictionaryEntry(spoken: "Extra", replacement: "Extra")], in: inbox))
    }

    func testASymlinkedInboxHoldsNothingAndOtherFilesAreNeverTouched() throws {
        let elsewhere = support.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let bystander = elsewhere.appendingPathComponent("\(UUID().uuidString).json")
        try Data("not a request".utf8).write(to: bystander)
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        try FileManager.default.createSymbolicLink(at: inbox, withDestinationURL: elsewhere)

        XCTAssertTrue(CustomDictionaryRequestInbox.pending(in: inbox).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path), "a symlinked inbox never deletes through the link")
        XCTAssertThrowsError(try CustomDictionaryRequestInbox.stage([CustomDictionaryEntry(spoken: "Acme", replacement: "Acme")], in: inbox))

        let real = support.appendingPathComponent("real-inbox")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let notes = real.appendingPathComponent("notes.json")
        try Data("keep me".utf8).write(to: notes)
        _ = CustomDictionaryRequestInbox.pending(in: real)
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path), "only <UUID>.json files are managed")
    }

    func testANewerHelpersRequestIsLeftAlone() throws {
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let newer = inbox.appendingPathComponent("\(id).json")
        try Data(#"{"version":2,"id":"\#(id)","createdAt":1800000000,"rules":[],"extra":true}"#.utf8).write(to: newer)
        XCTAssertTrue(CustomDictionaryRequestInbox.pending(in: inbox, now: Date(timeIntervalSince1970: 1_800_000_100)).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newer.path), "an app older than the helper must not delete its requests")
    }

    func testStaleTemporaryFilesAreCleared() throws {
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let stale = inbox.appendingPathComponent(".\(UUID().uuidString).tmp")
        try Data("{}".utf8).write(to: stale)
        let written = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: stale.path)[.modificationDate] as? Date)
        _ = CustomDictionaryRequestInbox.pending(in: inbox, now: written.addingTimeInterval(30))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stale.path), "a stage in progress is left alone")
        _ = CustomDictionaryRequestInbox.pending(in: inbox, now: written.addingTimeInterval(2 * 60 * 60))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    func testConcurrentStagingKeepsOneCopyAndTheCap() throws {
        let inbox = support.appendingPathComponent(CustomDictionaryRequestInbox.folderName)
        for index in 0..<(CustomDictionaryRequestInbox.maxPending - 1) {
            _ = try CustomDictionaryRequestInbox.stage([CustomDictionaryEntry(spoken: "Term\(index)", replacement: "Term\(index)")], in: inbox)
        }
        let rules = [CustomDictionaryEntry(spoken: "Kubernetes", replacement: "Kubernetes")]
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            _ = try? CustomDictionaryRequestInbox.stage(rules, in: inbox)
        }
        let waiting = CustomDictionaryRequestInbox.pending(in: inbox)
        XCTAssertEqual(waiting.count, CustomDictionaryRequestInbox.maxPending)
        XCTAssertEqual(waiting.filter { $0.entries == rules }.count, 1)
    }

    func testOneHugeCharacterCantPassTheLengthLimit() {
        let heavy = "a" + String(repeating: "\u{0301}", count: 2_000)
        XCTAssertEqual(heavy.count, 1)
        XCTAssertThrowsError(try CustomDictionaryValidation.validated([(term: heavy, heard: nil)]))
    }

    // MARK: Lock

    func testTheLockWaitsOnlySoLong() throws {
        let lockURL = support.appendingPathComponent(CustomDictionaryLockFile.name)
        let held = expectation(description: "held")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? CustomDictionaryTransaction.withLock(at: lockURL) {
                held.fulfill()
                release.wait()
            }
        }
        wait(for: [held], timeout: 5)
        var ran = false
        XCTAssertThrowsError(try CustomDictionaryTransaction.withLock(at: lockURL, timeout: 0.05) { ran = true })
        XCTAssertFalse(ran)
        release.signal()
    }

    func testTheLockFailsClosed() throws {
        try FileManager.default.createDirectory(at: support.appendingPathComponent(CustomDictionaryLockFile.name), withIntermediateDirectories: true)
        var ran = false
        XCTAssertThrowsError(try CustomDictionaryTransaction.withLock(at: support.appendingPathComponent(CustomDictionaryLockFile.name)) { ran = true })
        XCTAssertFalse(ran, "nothing runs without the lock")
    }

    // MARK: Store paths

    func testTheCLIPathWritesAndTheMCPPathOnlyStages() throws {
        let location = try location()
        let staged = try CustomDictionaryStore.requestApproval([CustomDictionaryAddition(term: "Kubernetes")], at: location)
        XCTAssertEqual(staged.results.map(\.outcome), [.pendingApproval])
        XCTAssertNil(saved(), "the MCP path never writes a rule")
        XCTAssertEqual(CustomDictionaryRequestInbox.pending(in: location.inboxURL).count, 1)

        let added = try CustomDictionaryStore.add([CustomDictionaryAddition(term: "PostHog", heard: "post hog")], at: location)
        XCTAssertEqual(added.results.map(\.outcome), [.added])
        XCTAssertEqual(saved(), "post hog -> PostHog")
        let again = try CustomDictionaryStore.add([CustomDictionaryAddition(term: "PostHog", heard: "Post Hog")], at: location)
        XCTAssertEqual(again.results.map(\.outcome), [.alreadyPresent])
        XCTAssertEqual(saved(), "post hog -> PostHog")
    }

    func testAnyOtherSpellingOfTheAppDomainIsRefused() {
        let home = URL(fileURLWithPath: "/Users/fixture-home")
        for domain in ["Com.JustinBetker.Draft", "COM.JUSTINBETKER.DRAFT", "com.example.other"] {
            guard case .refused = CustomDictionaryLocation.resolve(
                environment: [CustomDictionaryLocation.domainEnvironmentKey: domain],
                homeDirectory: home
            ) else {
                return XCTFail("\(domain) must not pass as a test domain")
            }
        }
    }

    func testOnlyPlainDomainsAreAccepted() {
        XCTAssertNil(CustomDictionaryLocation(domain: "../x", supportFolder: support))
        XCTAssertNil(CustomDictionaryLocation(domain: "nodots", supportFolder: support))
        XCTAssertNil(CustomDictionaryLocation(domain: "a/b.c", supportFolder: support))
        XCTAssertNotNil(CustomDictionaryLocation(domain: "test.transcripted.ok-1", supportFolder: support))
    }
}
