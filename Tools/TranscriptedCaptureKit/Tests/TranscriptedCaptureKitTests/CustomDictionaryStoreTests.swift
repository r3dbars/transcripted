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

    // MARK: Lock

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

    func testOnlyPlainDomainsAreAccepted() {
        XCTAssertNil(CustomDictionaryLocation(domain: "../x", supportFolder: support))
        XCTAssertNil(CustomDictionaryLocation(domain: "nodots", supportFolder: support))
        XCTAssertNil(CustomDictionaryLocation(domain: "a/b.c", supportFolder: support))
        XCTAssertNotNil(CustomDictionaryLocation(domain: "test.transcripted.ok-1", supportFolder: support))
    }
}
