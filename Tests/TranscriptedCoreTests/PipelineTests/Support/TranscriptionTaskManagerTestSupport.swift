import XCTest
import Combine
import AVFoundation
import FluidAudio
@testable import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
final class TranscriptionTaskManagerMetadataTests: XCTestCase {
    var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
    }

    func makeManager(
        speechToText: (any SpeechToTextEngine)? = nil,
        diarization: (any DiarizationEngine)? = nil,
        retainedAudioDirectory: URL? = nil,
        retainedAudioDirectoryProvider: (() -> URL?)? = nil,
        statsStore: (any StatsStore)? = nil,
        failedQueueURL: URL? = nil
    ) -> TranscriptionTaskManager {
        let paths = CoreStoragePaths(
            transcripts: tempDirectory.appendingPathComponent("transcripts"),
            speakerDB: tempDirectory.appendingPathComponent("speakers.sqlite"),
            statsDB: tempDirectory.appendingPathComponent("stats.sqlite"),
            failedQueue: failedQueueURL ?? tempDirectory.appendingPathComponent("failed_transcriptions.json"),
            speakerClips: tempDirectory.appendingPathComponent("speaker_clips"),
            audioCaptures: tempDirectory.appendingPathComponent("audio"),
            logs: tempDirectory.appendingPathComponent("logs")
        )

        try? FileManager.default.createDirectory(at: paths.transcripts, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.speakerClips, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.logs, withIntermediateDirectories: true)

        let resolvedSpeechToText = speechToText ?? MetadataStubSpeechToTextEngine()
        let resolvedDiarization = diarization ?? MetadataStubDiarizationEngine()

        return TranscriptionTaskManager(
            failedTranscriptionManager: FailedTranscriptionManager(paths: paths),
            speechToText: resolvedSpeechToText,
            diarization: resolvedDiarization,
            speakerStore: SpeakerDatabase(path: paths.speakerDB.path),
            speakerClipsDirectory: paths.speakerClips,
            cleanupDirectories: [paths.audioCaptures, paths.speakerClips],
            retainedAudioDirectory: retainedAudioDirectory,
            retainedAudioDirectoryProvider: retainedAudioDirectoryProvider,
            statsStore: statsStore ?? MetadataCapturingStatsStore()
        )
    }


    func writeMonoWAV(
        to url: URL,
        duration: TimeInterval,
        sampleRate: Double = 16_000,
        amplitude: Float = 0.25
    ) throws {
        let frameCount = Int(duration * sampleRate)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            return XCTFail("Failed to create test audio format")
        }

        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            return XCTFail("Failed to create test audio buffer")
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        if let channelData = buffer.floatChannelData?[0] {
            for index in 0..<frameCount {
                channelData[index] = amplitude
            }
        }

        try file.write(from: buffer)
    }

    func singleSpeakerSegments(duration: TimeInterval = 2.0) -> [SpeakerSegment] {
        [
            SpeakerSegment(
                speakerId: 1,
                startTime: 0,
                endTime: duration,
                embedding: [Float](repeating: 0.42, count: 256),
                qualityScore: 0.95
            )
        ]
    }

    // The deadline is a hang guard, not a speed check: on a loaded Mac a
    // 2-3 s budget timed out on work that always finishes.
    func waitUntil(
        timeout: TimeInterval = 60.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }

}

@available(macOS 14.0, *)
final class MetadataCapturingStatsStore: StatsStore {
    private let lock = NSLock()
    private var sessions: [RecordingMetadata] = []

    var recordedSessions: [RecordingMetadata] {
        lock.lock()
        defer { lock.unlock() }
        return sessions
    }

    func recordSession(_ metadata: RecordingMetadata) {
        lock.lock()
        sessions.append(metadata)
        lock.unlock()
    }

    func getTotalRecordingsCount() -> Int {
        recordedSessions.count
    }

    func getRecordings(from startDate: Date, to endDate: Date) -> [RecordingMetadata] {
        recordedSessions.filter { $0.date >= startDate && $0.date <= endDate }
    }

    func recordingExists(transcriptPath: String) -> Bool {
        recordedSessions.contains { $0.transcriptPath == transcriptPath }
    }
}

@available(macOS 14.0, *)
@MainActor
final class MetadataStubSpeechToTextEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady: Bool
    var initializeCallCount = 0
    private let transcript: String
    /// What the mic says, when it should differ from the call. Identical
    /// words at the same time on both tracks read as the call heard through
    /// the speakers, and the mic copy is removed.
    private let micTranscript: String?
    private let transcribeError: Error?

    init(isReady: Bool = true, transcript: String = "", micTranscript: String? = nil, transcribeError: Error? = nil) {
        self.isReady = isReady
        self.transcript = transcript
        self.micTranscript = micTranscript
        self.transcribeError = transcribeError
    }

    func initialize() async {
        initializeCallCount += 1
        isReady = true
    }
    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        if let transcribeError {
            throw transcribeError
        }
        if source == .microphone, let micTranscript { return micTranscript }
        return transcript
    }
    func cleanup() {
        isReady = false
    }
}

@available(macOS 14.0, *)
@MainActor
final class BlockingMetadataStubSpeechToTextEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private(set) var didStart = false
    private(set) var didReturn = false
    private(set) var sawCancellation = false
    private var shouldRelease = false
    private let transcript: String

    init(transcript: String) {
        self.transcript = transcript
    }

    func initialize() async {
        isReady = true
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        didStart = true
        while !shouldRelease {
            if Task.isCancelled {
                sawCancellation = true
                throw CancellationError()
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        didReturn = true
        return transcript
    }

    func release() {
        shouldRelease = true
    }

    func cleanup() {
        isReady = false
    }
}

@available(macOS 14.0, *)
@MainActor
final class MetadataStubDiarizationEngine: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady: Bool
    var initializeCallCount = 0
    var activeRunDescriptor: DiarizationRunDescriptor
    /// Swapped in by `initialize()`, the way a failed Nemotron load leaves
    /// `DiarizationService` running pyannote.
    private let runDescriptorAfterInitialize: DiarizationRunDescriptor?
    private let segments: [SpeakerSegment]

    init(
        isReady: Bool = true,
        segments: [SpeakerSegment] = [],
        runDescriptor: DiarizationRunDescriptor = DiarizationRunDescriptor(backend: .pyannote, voiceprintModel: nil),
        runDescriptorAfterInitialize: DiarizationRunDescriptor? = nil
    ) {
        self.isReady = isReady
        self.segments = segments
        self.activeRunDescriptor = runDescriptor
        self.runDescriptorAfterInitialize = runDescriptorAfterInitialize
    }

    func initialize() async {
        initializeCallCount += 1
        if let runDescriptorAfterInitialize {
            activeRunDescriptor = runDescriptorAfterInitialize
        }
        isReady = true
    }
    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] { segments }
    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] { segments }
    func cleanup() {
        isReady = false
    }
}
