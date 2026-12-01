import XCTest
@testable import TranscriptedCore

/// Promise: taking back one meeting's match (a deferred, discarded, collapsed or corrected
/// review) while a newer meeting has already matched the same person never throws away that
/// person's own accumulated same-condition voiceprint. Only an exemplar the rejected meeting
/// built alone is removed.
@available(macOS 14.0, *)
final class SpeakerExemplarRevertTests: XCTestCase {

    private var tempDirectory: URL!
    private var database: SpeakerDatabase!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerExemplarRevertTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        database = SpeakerDatabase(path: tempDirectory.appendingPathComponent("speakers.sqlite").path)
    }

    override func tearDownWithError() throws {
        database = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
    }

    private func axis(_ index: Int, dim: Int = 256) -> [Float] {
        var vector = [Float](repeating: 0, count: dim)
        vector[index] = 1
        return vector
    }

    /// `primary` plus `weight` of `secondary`, unit length.
    private func mix(_ primary: [Float], _ secondary: [Float], weight: Float) -> [Float] {
        SpeakerVectorMath.l2Normalize(zip(primary, secondary).map { $0 + weight * $1 })
    }

    private func storedExemplars(_ profileId: UUID) -> [SpeakerExemplarPolicy.Exemplar] {
        database.queue.sync { database.exemplarsImpl(forProfileId: profileId) }
    }

    func testRevertingAnOverlappingMeetingKeepsThePersonsBlendedSameConditionExemplar() throws {
        let inRoomVoice = axis(0)
        let callVoice = axis(1)

        // Rowan Pike: one in-room seed, then three call meetings that build one call exemplar.
        let profile = database.addOrUpdateSpeaker(embedding: inRoomVoice, existingId: nil)
        database.setDisplayName(id: profile.id, name: "Rowan Pike", source: NameSource.userManual)
        for _ in 0..<3 {
            _ = database.addOrUpdateSpeaker(embedding: callVoice, existingId: profile.id)
        }
        let built = storedExemplars(profile.id)
        XCTAssertEqual(built.count, 1)
        XCTAssertGreaterThanOrEqual(built.first?.segmentCount ?? 0, 3)
        let snapshot = try XCTUnwrap(database.getSpeaker(id: profile.id))

        // Meeting 1 (review still open) folds a ~0.9-cosine call sample in; Meeting 2 matches
        // Rowan for real before that review is answered.
        let rejected = mix(callVoice, axis(2), weight: 0.484)
        XCTAssertEqual(SpeakerVectorMath.cosineSimilarity(rejected, callVoice), 0.9, accuracy: 0.01)
        _ = database.addOrUpdateSpeaker(embedding: rejected, existingId: profile.id)
        _ = database.addOrUpdateSpeaker(embedding: callVoice, existingId: profile.id)
        let countBeforeRevert = try XCTUnwrap(storedExemplars(profile.id).first?.segmentCount)

        // Meeting 1's review is deferred / reverted.
        database.revertMatchContribution(snapshot: snapshot, rejectedEmbedding: rejected)

        let after = storedExemplars(profile.id)
        XCTAssertEqual(after.count, 1, "Rowan's call exemplar must survive the revert")
        XCTAssertEqual(after.first?.segmentCount, countBeforeRevert - 1, "only the rejected session comes off")

        let reloaded = try XCTUnwrap(database.getSpeaker(id: profile.id))
        XCTAssertEqual(reloaded.callCount, snapshot.callCount + 1, "Meeting 2 still counts")
        let freshCallSample = mix(callVoice, axis(3), weight: 0.2)
        let bar = database.thresholds.autoAcceptSimilarity
        XCTAssertGreaterThanOrEqual(
            SpeakerVectorMath.bestSimilarity(
                candidate: freshCallSample,
                average: reloaded.embedding,
                exemplars: reloaded.exemplars
            ),
            bar,
            "a fresh call sample from Rowan still clears the auto-accept bar"
        )
        let match = database.matchSpeaker(embedding: freshCallSample, threshold: 0.6)
        XCTAssertEqual(match?.profile.id, profile.id)
        XCTAssertGreaterThanOrEqual(match?.similarity ?? 0, bar)
    }

    func testRevertingAnOverlappingMeetingRemovesAnExemplarThatMeetingBuiltAlone() throws {
        let inRoomVoice = axis(10)
        let wrongCallVoice = axis(11)

        let profile = database.addOrUpdateSpeaker(embedding: inRoomVoice, existingId: nil)
        database.setDisplayName(id: profile.id, name: "Juniper Hale", source: NameSource.userManual)
        let snapshot = try XCTUnwrap(database.getSpeaker(id: profile.id))

        // Meeting 1 wrongly seeds a call exemplar; Meeting 2 is a valid in-room match the
        // average already covers, so it adds no exemplar.
        _ = database.addOrUpdateSpeaker(embedding: wrongCallVoice, existingId: profile.id)
        _ = database.addOrUpdateSpeaker(embedding: inRoomVoice, existingId: profile.id)
        XCTAssertEqual(storedExemplars(profile.id).map(\.segmentCount), [1])

        database.revertMatchContribution(snapshot: snapshot, rejectedEmbedding: wrongCallVoice)

        XCTAssertTrue(storedExemplars(profile.id).isEmpty, "the rejected meeting's only exemplar is removed")
        XCTAssertNil(database.matchSpeaker(embedding: wrongCallVoice, threshold: 0.6))
        XCTAssertEqual(database.matchSpeaker(embedding: inRoomVoice, threshold: 0.6)?.profile.id, profile.id)
    }

    func testRevertPolicyLeavesExemplarsAloneWhenTheAverageCoveredTheRejectedSample() {
        let average = axis(0, dim: 8)
        let distinct = SpeakerExemplarPolicy.Exemplar(embedding: axis(1, dim: 8), segmentCount: 4)
        let rejected = mix(average, axis(2, dim: 8), weight: 0.1)

        let result = SpeakerExemplarPolicy.revertingContribution(
            current: [distinct],
            rejectedMean: rejected,
            average: average
        )

        XCTAssertEqual(result, [distinct])
    }
}
