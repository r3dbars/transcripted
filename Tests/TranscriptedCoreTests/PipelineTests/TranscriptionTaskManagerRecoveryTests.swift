import AVFoundation
import Combine
import XCTest
import FluidAudio
@testable import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
final class TranscriptionTaskManagerRecoveryTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
    }

    func testRecoversOrphanedRecordingWithCorruptHeader() async throws {
        let (manager, paths) = makeManager()

        let micURL = paths.audioCaptures.appendingPathComponent("meeting_crash_mic.wav")
        try writeMonoWAV(to: micURL, sampleRate: 48_000, samples: Array(repeating: 0.5, count: 9_600))
        try corruptHeaderSizes(at: micURL)
        try backdate(micURL)
        XCTAssertEqual(try AVAudioFile(forReading: micURL).length, 0)

        let startedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let journalURL = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: "meeting_crash_mic.wav",
            segments: [.init(filename: "meeting_crash_mic.wav", gapBefore: 0)],
            startedAt: startedAt
        )

        let recovered = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)

        XCTAssertEqual(recovered, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))

        let entry = try XCTUnwrap(manager.failedTranscriptionManager.failedTranscriptions.first)
        XCTAssertEqual(entry.micAudioURL, micURL)
        XCTAssertEqual(entry.recordingDate, startedAt)
        XCTAssertTrue(entry.isRetryable)

        // The header repair must make the recovered audio actually readable.
        XCTAssertEqual(try AVAudioFile(forReading: micURL).length, 9_600)
    }

    // MARK: - Multi-Segment & Crash-Mid-Merge Recovery

    func testRecoveryRemergesAllSegmentsAfterCrashMidMerge() async throws {
        let (manager, paths) = makeManager()

        let primaryURL = paths.audioCaptures.appendingPathComponent("meeting_midmerge_mic.wav")
        let recoveryURL = paths.audioCaptures.appendingPathComponent("meeting_midmerge_mic_recovery.wav")
        let partialURL = paths.audioCaptures.appendingPathComponent("meeting_midmerge_mic_merged.partial.wav")
        try writeMonoWAV(to: primaryURL, sampleRate: 48_000, samples: Array(repeating: 0.3, count: 4_800))
        try writeMonoWAV(to: recoveryURL, sampleRate: 48_000, samples: Array(repeating: 0.6, count: 4_800))
        // What a crash partway through the stop-time merge leaves behind.
        try writeMonoWAV(to: partialURL, sampleRate: 16_000, samples: Array(repeating: 0.3, count: 800))
        for url in [primaryURL, recoveryURL, partialURL] {
            try backdate(url)
        }

        _ = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: "meeting_midmerge_mic.wav",
            segments: [
                .init(filename: "meeting_midmerge_mic.wav", gapBefore: 0),
                .init(filename: "meeting_midmerge_mic_recovery.wav", gapBefore: 0.1)
            ],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        let recovered = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)

        XCTAssertEqual(recovered, 1)
        let entry = try XCTUnwrap(manager.failedTranscriptionManager.failedTranscriptions.first)
        XCTAssertEqual(entry.micAudioURL.lastPathComponent, "meeting_midmerge_mic_merged.wav")
        // 1,600 + 1,600 gap + 1,600 frames at 16 kHz, not the 800-frame partial.
        let merged = try AVAudioFile(forReading: entry.micAudioURL)
        XCTAssertGreaterThan(merged.length, 4_700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path))
    }

    func testRecoveryKeepsFinishedMergeWhenASegmentWasAlreadyDeleted() async throws {
        let (manager, paths) = makeManager()

        let recoveryURL = paths.audioCaptures.appendingPathComponent("meeting_halfclean_mic_recovery.wav")
        let mergedURL = paths.audioCaptures.appendingPathComponent("meeting_halfclean_mic_merged.wav")
        try writeMonoWAV(to: recoveryURL, sampleRate: 48_000, samples: Array(repeating: 0.6, count: 4_800))
        try writeMonoWAV(to: mergedURL, sampleRate: 16_000, samples: Array(repeating: 0.4, count: 4_800))
        try backdate(recoveryURL)
        try backdate(mergedURL)

        _ = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: "meeting_halfclean_mic.wav",
            segments: [
                .init(filename: "meeting_halfclean_mic.wav", gapBefore: 0),
                .init(filename: "meeting_halfclean_mic_recovery.wav", gapBefore: 0.1)
            ],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        let recovered = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)

        XCTAssertEqual(recovered, 1)
        let entry = try XCTUnwrap(manager.failedTranscriptionManager.failedTranscriptions.first)
        XCTAssertEqual(entry.micAudioURL.lastPathComponent, "meeting_halfclean_mic_merged.wav")
        XCTAssertEqual(try AVAudioFile(forReading: entry.micAudioURL).length, 4_800)
    }

    func testRecoveryPromotesExistingTimeoutRowWithoutDuplicatingIt() async throws {
        let (manager, paths) = makeManager()
        let primaryURL = paths.audioCaptures.appendingPathComponent("meeting_timeout_mic.wav")
        let recoveryURL = paths.audioCaptures.appendingPathComponent("meeting_timeout_recovery.wav")
        let failedID = UUID()
        try writeMonoWAV(to: primaryURL, sampleRate: 48_000, samples: Array(repeating: 0.3, count: 4_800))
        try writeMonoWAV(to: recoveryURL, sampleRate: 48_000, samples: Array(repeating: 0.6, count: 4_800))
        try backdate(primaryURL)
        try backdate(recoveryURL)

        let journalURL = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: primaryURL.lastPathComponent,
            segments: [
                .init(filename: primaryURL.lastPathComponent, gapBefore: 0),
                .init(filename: recoveryURL.lastPathComponent, gapBefore: 0.1)
            ],
            startedAt: Date(timeIntervalSince1970: 1_000),
            state: .stopping
        )
        XCTAssertTrue(manager.addFailedTranscriptionRetainingAvailableAudio(
            micAudioURL: primaryURL,
            systemAudioURL: nil,
            errorMessage: "Recording stop timed out before audio files were finalized.",
            taskId: failedID,
            archiveAudio: false,
            clearRecordingJournalAfterPersistence: false
        ))

        let recovered = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)

        XCTAssertEqual(recovered, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(manager.failedTranscriptionManager.failedTranscriptions.count, 1)
        let entry = try XCTUnwrap(manager.failedTranscriptionManager.failedTranscriptions.first)
        XCTAssertEqual(entry.id, failedID)
        XCTAssertEqual(entry.micAudioURL.lastPathComponent, "meeting_timeout_mic_merged.wav")
    }

    // MARK: - Live-Recording Finalizer & Queued Ownership Guards

    func testFinalizerOwnershipPreventsRecoveryHandoffAndDuplicateEntry() async throws {
        let (manager, paths) = makeManager()
        let micURL = paths.audioCaptures.appendingPathComponent("meeting_dup_mic.wav")
        try writeMonoWAV(to: micURL, sampleRate: 48_000, samples: Array(repeating: 0.5, count: 4_800))
        try backdate(micURL)

        let store = MeetingRecordingJournalStore(directory: paths.audioCaptures)
        let session = try store.begin(primaryMicURL: micURL)
        store.markStopping(session: session)
        store.flush()
        let journalURL = paths.audioCaptures.appendingPathComponent(
            "meeting_dup_mic" + MeetingRecordingJournalStore.filenameSuffix
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))

        let recoveredWhileFinalizing = await manager.recoverOrphanedRecordings(
            in: paths.audioCaptures, livenessWindow: 0, waitForRecentJournals: false
        )
        XCTAssertEqual(recoveredWhileFinalizing, 0)
        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))

        store.markFinalized(finalMicURL: micURL, session: session)
        store.flush()

        let recovered = await manager.recoverOrphanedRecordings(
            in: paths.audioCaptures, livenessWindow: 0, waitForRecentJournals: false
        )
        XCTAssertEqual(recovered, 1)
        XCTAssertEqual(manager.failedTranscriptionManager.failedTranscriptions.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))

        // A stale mutation from the ended token cannot resurrect the journal or duplicate the row.
        store.markFinalized(finalMicURL: micURL, session: session)
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        let recoveredAgain = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)
        XCTAssertEqual(recoveredAgain, 0)
        XCTAssertEqual(manager.failedTranscriptionManager.failedTranscriptions.count, 1)
    }

    func testOwnedSecondarySegmentJournalIsNotRepairedOrMergedBeforeSkipping() async throws {
        let (manager, paths) = makeManager()
        let primaryURL = paths.audioCaptures.appendingPathComponent("meeting_owned_secondary_mic.wav")
        let recoveryURL = paths.audioCaptures.appendingPathComponent("meeting_owned_secondary_mic_recovery.wav")
        let mergedURL = paths.audioCaptures.appendingPathComponent("meeting_owned_secondary_mic_merged.wav")
        try writeMonoWAV(to: primaryURL, sampleRate: 48_000, samples: Array(repeating: 0.3, count: 4_800))
        try writeMonoWAV(to: recoveryURL, sampleRate: 48_000, samples: Array(repeating: 0.6, count: 4_800))
        try corruptHeaderSizes(at: primaryURL)
        try backdate(primaryURL)
        try backdate(recoveryURL)
        let primaryBytesBefore = try Data(contentsOf: primaryURL)
        let recoveryBytesBefore = try Data(contentsOf: recoveryURL)

        let journalURL = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: primaryURL.lastPathComponent,
            segments: [
                .init(filename: primaryURL.lastPathComponent, gapBefore: 0),
                .init(filename: recoveryURL.lastPathComponent, gapBefore: 0.1)
            ],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        manager.reservedAudioURLsProvider = { [recoveryURL] }
        let recoveredWhileOwned = await manager.recoverOrphanedRecordings(
            in: paths.audioCaptures, livenessWindow: 0, waitForRecentJournals: false
        )
        XCTAssertEqual(recoveredWhileOwned, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mergedURL.path))
        XCTAssertEqual(try Data(contentsOf: primaryURL), primaryBytesBefore)
        XCTAssertEqual(try Data(contentsOf: recoveryURL), recoveryBytesBefore)

        manager.reservedAudioURLsProvider = nil
        let recoveredAfterRelease = await manager.recoverOrphanedRecordings(
            in: paths.audioCaptures, livenessWindow: 0, waitForRecentJournals: false
        )
        XCTAssertEqual(recoveredAfterRelease, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        let entry = try XCTUnwrap(manager.failedTranscriptionManager.failedTranscriptions.first)
        XCTAssertEqual(entry.micAudioURL.lastPathComponent, mergedURL.lastPathComponent)
        XCTAssertGreaterThan(try AVAudioFile(forReading: entry.micAudioURL).length, 3_000)
    }

    // MARK: - Symlink & Directory Containment Guards

    func testRejectsSymlinkedJournalAudioOutsideAndInsideManagedScratch() async throws {
        let (manager, paths) = makeManager()

        let outsideURL = tempDirectory.appendingPathComponent("outside.wav")
        try writeMonoWAV(to: outsideURL, sampleRate: 48_000, samples: Array(repeating: 0.5, count: 4_800))
        try corruptHeaderSizes(at: outsideURL)
        try backdate(outsideURL)
        let outsideBytes = try Data(contentsOf: outsideURL)

        let outsideLink = paths.audioCaptures.appendingPathComponent("meeting_symlink_mic.wav")
        try FileManager.default.createSymbolicLink(at: outsideLink, withDestinationURL: outsideURL)
        let outsideJournal = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: outsideLink.lastPathComponent,
            segments: [.init(filename: outsideLink.lastPathComponent, gapBefore: 0)],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        let siblingURL = paths.audioCaptures.appendingPathComponent("other-recording.wav")
        try writeMonoWAV(to: siblingURL, sampleRate: 48_000, samples: Array(repeating: 0.5, count: 4_800))
        try backdate(siblingURL)
        let siblingBytes = try Data(contentsOf: siblingURL)

        let siblingLink = paths.audioCaptures.appendingPathComponent("meeting_alias_mic.wav")
        try FileManager.default.createSymbolicLink(at: siblingLink, withDestinationURL: siblingURL)
        let siblingJournal = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: siblingLink.lastPathComponent,
            segments: [.init(filename: siblingLink.lastPathComponent, gapBefore: 0)],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        let recovered = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)

        XCTAssertEqual(recovered, 0)
        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: outsideURL), outsideBytes)
        XCTAssertEqual(try Data(contentsOf: siblingURL), siblingBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideJournal.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: siblingJournal.path))
    }

    func testRejectsRecoveryDirectoryOutsideManagedStorage() async throws {
        let (manager, _) = makeManager()
        let unmanagedDir = tempDirectory.appendingPathComponent("unmanaged", isDirectory: true)
        try FileManager.default.createDirectory(at: unmanagedDir, withIntermediateDirectories: true)
        let micURL = unmanagedDir.appendingPathComponent("meeting_unmanaged_mic.wav")
        try writeMonoWAV(to: micURL, sampleRate: 48_000, samples: Array(repeating: 0.5, count: 4_800))
        try corruptHeaderSizes(at: micURL)
        try backdate(micURL)
        let originalBytes = try Data(contentsOf: micURL)
        let journalURL = try writeJournal(
            in: unmanagedDir,
            primaryMicFilename: micURL.lastPathComponent,
            segments: [.init(filename: micURL.lastPathComponent, gapBefore: 0)],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        let recovered = await manager.recoverOrphanedRecordings(in: unmanagedDir)

        XCTAssertEqual(recovered, 0)
        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: micURL), originalBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
    }

    // MARK: - Stale Journal Cleanup Safety

    func testStaleJournalDirectoryIsNeverRecursivelyRemoved() async throws {
        let (manager, paths) = makeManager()
        let journalDirectory = paths.audioCaptures
            .appendingPathComponent("directory.recording.json", isDirectory: true)
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        let sentinelURL = journalDirectory.appendingPathComponent("keep.txt")
        FileManager.default.createFile(atPath: sentinelURL.path, contents: Data("keep".utf8))

        let staleJournalFile = try writeJournal(
            in: paths.audioCaptures,
            primaryMicFilename: "meeting_gone_mic.wav",
            segments: [.init(filename: "meeting_gone_mic.wav", gapBefore: 0)],
            startedAt: Date(timeIntervalSince1970: 1_000)
        )

        let recovered = await manager.recoverOrphanedRecordings(in: paths.audioCaptures)

        XCTAssertEqual(recovered, 0)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalDirectory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleJournalFile.path))
        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty)
    }

    // MARK: - Fixtures

    private func makeManager() -> (TranscriptionTaskManager, CoreStoragePaths) {
        let paths = CoreStoragePaths(
            transcripts: tempDirectory.appendingPathComponent("transcripts"),
            speakerDB: tempDirectory.appendingPathComponent("speakers.sqlite"),
            statsDB: tempDirectory.appendingPathComponent("stats.sqlite"),
            failedQueue: tempDirectory.appendingPathComponent("failed_transcriptions.json"),
            speakerClips: tempDirectory.appendingPathComponent("speaker_clips"),
            audioCaptures: tempDirectory.appendingPathComponent("audio"),
            logs: tempDirectory.appendingPathComponent("logs")
        )
        try? FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.speakerClips, withIntermediateDirectories: true)

        let manager = TranscriptionTaskManager(
            failedTranscriptionManager: FailedTranscriptionManager(paths: paths),
            speechToText: RecoveryStubSpeechToTextEngine(),
            diarization: RecoveryStubDiarizationEngine(),
            speakerStore: SpeakerDatabase(path: paths.speakerDB.path),
            speakerClipsDirectory: paths.speakerClips,
            cleanupDirectories: [paths.audioCaptures, paths.speakerClips],
            statsStore: RecoveryStubStatsStore()
        )
        return (manager, paths)
    }

    private func writeJournal(
        in directory: URL,
        primaryMicFilename: String,
        segments: [MeetingRecordingJournal.SegmentRecord],
        startedAt: Date,
        state: MeetingRecordingJournal.State = .recording
    ) throws -> URL {
        let journal = MeetingRecordingJournal(
            version: 1,
            state: state,
            startedAt: startedAt,
            updatedAt: startedAt,
            primaryMicFilename: primaryMicFilename,
            micSegments: segments,
            systemAudioFilename: nil,
            finalMicFilename: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let stem = (primaryMicFilename as NSString).deletingPathExtension
        let url = directory.appendingPathComponent(stem + MeetingRecordingJournalStore.filenameSuffix)
        try encoder.encode(journal).write(to: url, options: .atomic)
        return url
    }

    private func backdate(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: url.path
        )
    }

    private func corruptHeaderSizes(at url: URL) throws {
        let info = try WAVHeaderRepair.probe(at: url)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let headerOnlyRIFFSize = UInt32(info.dataSizeFieldOffset - 4)
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: withUnsafeBytes(of: headerOnlyRIFFSize.littleEndian) { Data($0) })
        try handle.seek(toOffset: UInt64(info.dataSizeFieldOffset))
        try handle.write(contentsOf: Data([0, 0, 0, 0]))
    }

    private func writeMonoWAV(to url: URL, sampleRate: Double, samples: [Float]) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ))
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channelData = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.withUnsafeBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else { return }
            channelData.update(from: baseAddress, count: samples.count)
        }
        try file.write(from: buffer)
        file.close()
    }
}

@available(macOS 14.0, *)
@MainActor
private final class RecoveryStubSpeechToTextEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true

    func initialize() async {}
    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String { "" }
    func cleanup() {}
}

@available(macOS 14.0, *)
@MainActor
private final class RecoveryStubDiarizationEngine: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true

    func initialize() async {}
    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] { [] }
    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] { [] }
    func cleanup() {}
}

/// Keeps recovery off the shared stats database.
@available(macOS 14.0, *)
private final class RecoveryStubStatsStore: StatsStore {
    func recordSession(_ metadata: RecordingMetadata) {}
    func getTotalRecordingsCount() -> Int { 0 }
    func getRecordings(from startDate: Date, to endDate: Date) -> [RecordingMetadata] { [] }
    func recordingExists(transcriptPath: String) -> Bool { false }
}
