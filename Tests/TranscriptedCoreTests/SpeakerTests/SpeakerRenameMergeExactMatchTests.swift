import Foundation
import XCTest
@testable import TranscriptedCore

/// Promises for renaming and merging people in Speakers, across the saved
/// transcript library:
/// - a row's `call_app_name:` is never read or rewritten as its `name:`, so a
///   rename or merge renames the body, leaves one `name:` key per row and keeps
///   the call app's evidence as it was (whether it agreed or conflicted);
/// - an Obsidian speaker tag is renamed only when it is exactly the old name's
///   tag (`speaker/alex` is not `speaker/alex-kim`);
/// - an unrelated note that isn't UTF-8 doesn't block a rename or merge;
/// - merging a named person into an unnamed voice names the voice's own
///   transcripts too, the same as merging the other way round;
/// - undoing a merge keeps a rename made after it.
@available(macOS 14.0, *)
final class SpeakerRenameMergeExactMatchTests: XCTestCase {
    private var temporaryDirectory: URL!
    private var speakerDatabase: SpeakerDatabase!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerRenameMergeExactMatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        speakerDatabase = SpeakerDatabase(path: temporaryDirectory.appendingPathComponent("speakers.sqlite").path)
    }

    override func tearDownWithError() throws {
        speakerDatabase = nil
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
    }

    // MARK: - Fixtures

    private func voice(_ axis: Int) -> [Float] {
        var vector = [Float](repeating: 0.01, count: 256)
        vector[axis] = 1
        return vector
    }

    /// One system voice saved with call-app evidence after its `name:` row.
    private func callTranscript(dbId: UUID, name: String, callAppName: String, agreement: String) -> String {
        """
        ---
        speakers:
          - id: "1"
            channel: system
            db_id: "\(dbId.uuidString)"
            name: "\(name)"
            confidence: low
            source: db_pending
            call_app_name: "\(callAppName)"
            call_app_agreement: \(agreement)
            call_app_seconds: 10.0
        ---

        [00:00] [System/\(name)] hello there
        """
    }

    private func write(_ content: String, named fileName: String) throws -> URL {
        let url = temporaryDirectory.appendingPathComponent(fileName)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func lines(_ content: String, withKey key: String) -> [String] {
        content.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("\(key): ") }
    }

    // MARK: - Call-app evidence survives rename and merge

    func testRowsReadTheirNameNotTheCallAppName() {
        let dbId = UUID()
        let content = callTranscript(dbId: dbId, name: "Speaker 1", callAppName: "Alex Kim", agreement: "no_voiceprint_guess")

        let rows = TranscriptSaver.parseFrontmatterSpeakerRows(in: content.components(separatedBy: "\n"))

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.dbId, dbId)
        XCTAssertEqual(rows.first?.name, "Speaker 1")
    }

    func testRenamingAVoiceWhoseCallAppNameConflictsRenamesTheBodyAndKeepsTheEvidence() {
        let dbId = UUID()
        var content = callTranscript(dbId: dbId, name: "Speaker 1", callAppName: "Alex Kim", agreement: "conflicts")

        XCTAssertTrue(TranscriptSaver.applyRetroactiveRename(in: &content, dbId: dbId, newName: "Jordan Lee", fileName: "call.md"))

        XCTAssertEqual(lines(content, withKey: "name"), [#"name: "Jordan Lee""#], content)
        XCTAssertEqual(lines(content, withKey: "call_app_name"), [#"call_app_name: "Alex Kim""#], content)
        XCTAssertTrue(content.contains("[System/Jordan Lee] hello there"), content)
        XCTAssertFalse(content.contains("Speaker 1"), content)
    }

    func testRenamingAVoiceWhoseCallAppNameAgreedKeepsTheCallAppsReadAsHistory() {
        let dbId = UUID()
        var content = callTranscript(dbId: dbId, name: "Alex Kim", callAppName: "Alex Kim", agreement: "agrees")

        XCTAssertTrue(TranscriptSaver.applyRetroactiveRename(in: &content, dbId: dbId, newName: "Alexandra Kim", fileName: "call.md"))

        XCTAssertEqual(lines(content, withKey: "name"), [#"name: "Alexandra Kim""#], content)
        XCTAssertEqual(lines(content, withKey: "call_app_name"), [#"call_app_name: "Alex Kim""#], content)
        XCTAssertTrue(content.contains("[System/Alexandra Kim] hello there"), content)
    }

    func testMergingAVoiceWithCallAppEvidenceRenamesTheBodyAndKeepsTheEvidence() throws {
        let source = speakerDatabase.addOrUpdateSpeaker(embedding: voice(1), existingId: nil)
        let target = speakerDatabase.addOrUpdateSpeaker(embedding: voice(2), existingId: nil)
        speakerDatabase.setDisplayName(id: target.id, name: "Riley Park", source: NameSource.userManual)
        let url = try write(
            callTranscript(dbId: source.id, name: "Speaker 1", callAppName: "Riley Park", agreement: "no_voiceprint_guess"),
            named: "merge-call.md"
        )

        let outcome = try SpeakerIdentityMutationService.apply(
            .merge(sourceId: source.id, targetId: target.id),
            speakerDB: speakerDatabase,
            directory: temporaryDirectory
        )

        XCTAssertTrue(outcome.succeeded)
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(lines(saved, withKey: "name"), [#"name: "Riley Park""#], saved)
        XCTAssertEqual(lines(saved, withKey: "call_app_name"), [#"call_app_name: "Riley Park""#], saved)
        XCTAssertEqual(lines(saved, withKey: "db_id"), [#"db_id: "\#(target.id.uuidString)""#], saved)
        XCTAssertTrue(saved.contains("[System/Riley Park] hello there"), saved)
    }

    // MARK: - Obsidian tags

    func testRenameChangesOnlyTheOldNamesOwnSpeakerTag() {
        let alex = UUID()
        let alexKim = UUID()
        var content = """
        ---
        speakers:
          - id: "1"
            channel: system
            db_id: "\(alex.uuidString)"
            name: "Alex"
            confidence: high
            source: db
          - id: "2"
            channel: system
            db_id: "\(alexKim.uuidString)"
            name: "Alex Kim"
            confidence: high
            source: db
        tags:
          - transcripted
          - meeting
          - speaker/alex
          - speaker/alex-kim
        ---

        [00:00] [System/Alex] one
        [00:05] [System/Alex Kim] two
        """

        XCTAssertTrue(TranscriptSaver.applyRetroactiveRename(in: &content, dbId: alex, newName: "Alexis", fileName: "tags.md"))

        let tags = content.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- speaker/") }
        XCTAssertEqual(tags, ["- speaker/alexis", "- speaker/alex-kim"], content)
        XCTAssertTrue(content.contains("[System/Alexis] one"), content)
        XCTAssertTrue(content.contains("[System/Alex Kim] two"), content)
    }

    // MARK: - Library scans

    func testANonUTF8NoteWithoutThePersonDoesNotBlockARename() throws {
        let speaker = speakerDatabase.addOrUpdateSpeaker(embedding: voice(3), existingId: nil)
        speakerDatabase.setDisplayName(id: speaker.id, name: "Speaker 1", source: NameSource.userManual)
        let transcript = try write(
            callTranscript(dbId: speaker.id, name: "Speaker 1", callAppName: "Sam Ortiz", agreement: "no_voiceprint_guess"),
            named: "call.md"
        )
        // An old Latin-1 note in the same vault: "Café notes".
        try Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0x6E, 0x6F, 0x74, 0x65, 0x73, 0x0A])
            .write(to: temporaryDirectory.appendingPathComponent("old-note.md"))

        let outcome = try SpeakerIdentityMutationService.apply(
            .rename(profileId: speaker.id, newName: "Sam Ortiz"),
            speakerDB: speakerDatabase,
            directory: temporaryDirectory
        )

        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.updatedTranscriptCount, 1)
        XCTAssertEqual(speakerDatabase.getSpeaker(id: speaker.id)?.displayName, "Sam Ortiz")
        XCTAssertTrue(try String(contentsOf: transcript, encoding: .utf8).contains("[System/Sam Ortiz] hello there"))
    }

    func testMergingANamedPersonIntoAnUnnamedVoiceNamesTheVoicesOwnTranscripts() throws {
        let named = speakerDatabase.addOrUpdateSpeaker(embedding: voice(4), existingId: nil)
        speakerDatabase.setDisplayName(id: named.id, name: "Marcus", source: NameSource.userManual)
        let unnamed = speakerDatabase.addOrUpdateSpeaker(embedding: voice(5), existingId: nil)
        let namedURL = try write(
            callTranscript(dbId: named.id, name: "Marcus", callAppName: "Marcus", agreement: "agrees"),
            named: "named.md"
        )
        let unnamedURL = try write(
            callTranscript(dbId: unnamed.id, name: "Speaker 2", callAppName: "Marcus", agreement: "no_voiceprint_guess"),
            named: "unnamed.md"
        )

        let outcome = try SpeakerIdentityMutationService.apply(
            .merge(sourceId: named.id, targetId: unnamed.id),
            speakerDB: speakerDatabase,
            directory: temporaryDirectory
        )

        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.resolvedDisplayName, "Marcus")
        XCTAssertEqual(speakerDatabase.getSpeaker(id: unnamed.id)?.displayName, "Marcus")
        for url in [namedURL, unnamedURL] {
            let saved = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(lines(saved, withKey: "name"), [#"name: "Marcus""#], saved)
            XCTAssertEqual(lines(saved, withKey: "db_id"), [#"db_id: "\#(unnamed.id.uuidString)""#], saved)
            XCTAssertTrue(saved.contains("[System/Marcus] hello there"), saved)
        }
    }

    // MARK: - Undo merge

    func testUndoingAMergeKeepsARenameMadeAfterIt() throws {
        let absorbed = speakerDatabase.addOrUpdateSpeaker(embedding: voice(6), existingId: nil)
        let keeper = speakerDatabase.addOrUpdateSpeaker(embedding: voice(7), existingId: nil)
        speakerDatabase.setDisplayName(id: keeper.id, name: "Alex", source: NameSource.userManual)
        try speakerDatabase.mergeProfiles(sourceId: absorbed.id, into: keeper.id)
        speakerDatabase.setDisplayName(id: keeper.id, name: "Alex Kim", source: NameSource.userManual)

        XCTAssertTrue(speakerDatabase.unmergeMostRecent(forTargetId: keeper.id))

        XCTAssertEqual(speakerDatabase.getSpeaker(id: keeper.id)?.displayName, "Alex Kim")
        XCTAssertEqual(speakerDatabase.getSpeaker(id: keeper.id)?.nameSource, NameSource.userManual)
        XCTAssertNotNil(speakerDatabase.getSpeaker(id: absorbed.id), "the absorbed voice comes back")
        XCTAssertNil(speakerDatabase.getSpeaker(id: absorbed.id)?.displayName)
    }

    func testUndoingAMergeWithNoLaterRenameRestoresTheKeepersOwnName() throws {
        let absorbed = speakerDatabase.addOrUpdateSpeaker(embedding: voice(8), existingId: nil)
        speakerDatabase.setDisplayName(id: absorbed.id, name: "Marcus", source: NameSource.userManual)
        let keeper = speakerDatabase.addOrUpdateSpeaker(embedding: voice(9), existingId: nil)
        try speakerDatabase.mergeProfiles(sourceId: absorbed.id, into: keeper.id)
        XCTAssertEqual(speakerDatabase.getSpeaker(id: keeper.id)?.displayName, "Marcus")

        XCTAssertTrue(speakerDatabase.unmergeMostRecent(forTargetId: keeper.id))

        XCTAssertNil(speakerDatabase.getSpeaker(id: keeper.id)?.displayName, "the unnamed voice was unnamed before the merge")
        XCTAssertEqual(speakerDatabase.getSpeaker(id: absorbed.id)?.displayName, "Marcus")
    }
}
