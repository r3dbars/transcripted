import XCTest
import Combine
import FluidAudio
import AVFoundation
@testable import TranscriptedCore

@available(macOS 14.0, *)
final class TranscriptionPipelineHelpersTests: XCTestCase {

    func testLanguageSamplingSpansRecordingAndDoesNotRepeatShortEvidence() {
        let early = alternatingSamples(amplitude: 0.02, count: 160_000)
        let middle = alternatingSamples(amplitude: 0.04, count: 160_000)
        let late = alternatingSamples(amplitude: 0.08, count: 160_000)
        let windows = Transcription.representativeLanguageSamples(tracks: [early + middle + late])
        XCTAssertEqual(windows.count, 3)
        XCTAssertEqual(windows.map { abs($0[0]) }, [0.02, 0.04, 0.08])
        XCTAssertTrue(windows.allSatisfy { $0.count <= 160_000 })
        let short = alternatingSamples(amplitude: 0.04, count: 48_000)
        XCTAssertEqual(Transcription.representativeLanguageSamples(tracks: [short, short]).count, 1)
        XCTAssertTrue(Transcription.representativeLanguageSamples(tracks: [[Float](repeating: 0, count: 480_000)]).isEmpty)
    }

    @MainActor
    func testLanguageContextResolvedOnceAndSharedAcrossBothTracks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let mic = root.appendingPathComponent("mic.wav")
        let system = root.appendingPathComponent("system.wav")
        let samples = alternatingSamples(amplitude: 0.08, count: 480_000)
        try writeMonoWAV(to: mic, samples: samples)
        try writeMonoWAV(to: system, samples: samples)
        let engine = LanguageTrackingEngine()
        let transcription = Transcription(
            speechToText: engine,
            diarization: PipelineStubDiarizationEngine(segments: [speakerSegment(speakerId: 0, start: 0, end: 30, embedding: [1, 0], qualityScore: 0.95)]),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )
        let result = try await transcription.transcribeMultichannel(micURL: mic, systemURL: system)
        XCTAssertEqual(engine.resolutions, 1)
        XCTAssertEqual(engine.windows, 3)
        XCTAssertTrue(engine.sources.contains(.microphone))
        XCTAssertTrue(engine.sources.contains(.system))
        XCTAssertTrue(engine.contexts.allSatisfy { $0 == result.languageContext })
        XCTAssertEqual(result.languageContext?.languageCode, "fi")
        _ = try await transcription.transcribeMicrophoneOnly(micURL: mic, languageSelection: .explicit(code: "de"))
        XCTAssertEqual(engine.resolutions, 2)
        XCTAssertEqual(engine.contexts.last?.languageCode, "de")
    }

    /// An engine that doesn't detect language from audio (Parakeet, Apple Speech)
    /// gets no sample windows, and the meeting still resolves language once and
    /// transcribes both tracks with that context.
    @MainActor
    func testEngineThatIgnoresLanguageSamplesIsHandedNone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let mic = root.appendingPathComponent("mic.wav")
        let system = root.appendingPathComponent("system.wav")
        let samples = alternatingSamples(amplitude: 0.08, count: 480_000)
        try writeMonoWAV(to: mic, samples: samples)
        try writeMonoWAV(to: system, samples: samples)
        let engine = LanguageTrackingEngine()
        engine.usesRepresentativeLanguageSamples = false
        engine.windows = -1
        let transcription = Transcription(
            speechToText: engine,
            diarization: PipelineStubDiarizationEngine(segments: [speakerSegment(speakerId: 0, start: 0, end: 30, embedding: [1, 0], qualityScore: 0.95)]),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )
        let result = try await transcription.transcribeMultichannel(micURL: mic, systemURL: system)
        XCTAssertEqual(engine.resolutions, 1)
        XCTAssertEqual(engine.windows, 0)
        XCTAssertTrue(engine.sources.contains(.microphone))
        XCTAssertTrue(engine.sources.contains(.system))
        XCTAssertTrue(engine.contexts.allSatisfy { $0 == result.languageContext })

        engine.windows = -1
        _ = try await transcription.transcribeMicrophoneOnly(micURL: mic)
        XCTAssertEqual(engine.resolutions, 2)
        XCTAssertEqual(engine.windows, 0)
    }

    @MainActor
    func testLegacySpeechEngineRejectsExplicitLanguageRatherThanIgnoringIt() async throws {
        let engine = PipelineStubSpeechToTextEngine(transcript: "legacy")
        let context = try await engine.resolveLanguage(representativeSamples: [], selection: .automatic)
        XCTAssertEqual(context.resolution, .unsupported)
        do {
            _ = try await engine.resolveLanguage(representativeSamples: [], selection: .explicit(code: "fi"))
            XCTFail("An unsupported engine must not claim explicit-language transcription")
        } catch TranscriptionLanguageError.explicitLanguageUnsupported { }
    }

    func testResolvingRemapChainsCollapsesGhostMergeThroughClusterLink() {
        // Ghost cluster 7 was force-merged onto cluster 3, then the
        // cross-cluster link pass pointed 3 at representative 1 and dropped 3
        // from the match results. A single lookup used to resolve 7 to a
        // cluster with no persistent id behind it.
        let resolved = Transcription.resolvingRemapChains([7: 3, 3: 1])

        XCTAssertEqual(resolved[7], 1)
        XCTAssertEqual(resolved[3], 1)
    }

    func testResolvingRemapChainsLeavesSingleHopsAloneAndTerminatesOnCycles() {
        XCTAssertEqual(Transcription.resolvingRemapChains([2: 0]), [2: 0])
        XCTAssertTrue(Transcription.resolvingRemapChains([:]).isEmpty)

        // A cycle cannot happen today, but must not hang if a third pass ever
        // introduces one. Resolving to itself is inert: every read site uses
        // `remap[id] ?? id`.
        let cyclic = Transcription.resolvingRemapChains([4: 5, 5: 4])
        XCTAssertEqual(cyclic.count, 2)
        XCTAssertNotNil(cyclic[4])
        XCTAssertNotNil(cyclic[5])
    }

    func testEmbeddingWeightUsesExpectedThresholds() {
        XCTAssertEqual(Transcription.embeddingWeight(forMicFraction: 0.20), 1.0)
        XCTAssertEqual(Transcription.embeddingWeight(forMicFraction: 0.35), 0.5)
        XCTAssertEqual(Transcription.embeddingWeight(forMicFraction: 0.60), 0.2)
        XCTAssertNil(Transcription.embeddingWeight(forMicFraction: 0.85))
    }

    @MainActor
    func testSystemDiarizationNoSpeechContinuesWhenMicTrackExists() async throws {
        let segments = try await Transcription.diarizeSystemAudio(
            samples: [Float](repeating: 0, count: 16_000),
            diarization: PipelineStubDiarizationEngine(error: DiarizationResultError.noSpeechDetected),
            hasMicTrack: true
        )

        XCTAssertTrue(segments.isEmpty)
    }

    @MainActor
    func testSystemDiarizationNoSpeechStillFailsWithoutMicTrack() async {
        do {
            _ = try await Transcription.diarizeSystemAudio(
                samples: [Float](repeating: 0, count: 16_000),
                diarization: PipelineStubDiarizationEngine(error: DiarizationResultError.noSpeechDetected),
                hasMicTrack: false
            )
            XCTFail("Expected no-speech error to propagate")
        } catch DiarizationResultError.noSpeechDetected {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testSystemDiarizationDoesNotHideOtherFailures() async {
        let expected = NSError(
            domain: "TranscriptionPipelineHelpersTests",
            code: 41,
            userInfo: [NSLocalizedDescriptionKey: "Diarization model failed"]
        )

        do {
            _ = try await Transcription.diarizeSystemAudio(
                samples: [Float](repeating: 0, count: 16_000),
                diarization: PipelineStubDiarizationEngine(error: expected),
                hasMicTrack: true
            )
            XCTFail("Expected diarization failure to propagate")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, expected.domain)
            XCTAssertEqual(error.code, expected.code)
        }
    }

    @MainActor
    func testSystemDiarizationDoesNotInferNoSpeechFromArbitraryErrorText() async {
        let error = NSError(
            domain: "UnrelatedEngine",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "No speech detected in audio"]
        )

        do {
            _ = try await Transcription.diarizeSystemAudio(
                samples: [Float](repeating: 0, count: 16_000),
                diarization: PipelineStubDiarizationEngine(error: error),
                hasMicTrack: true
            )
            XCTFail("Expected untyped engine error to propagate")
        } catch let caught as NSError {
            XCTAssertEqual(caught.domain, error.domain)
            XCTAssertEqual(caught.code, error.code)
        }
    }

    func testAudioCaptureStartStateWaitsForFreshSystemAudioFile() {
        let readyURL = URL(fileURLWithPath: "/tmp/system.wav")

        XCTAssertEqual(
            AudioCaptureStartState.meetingCaptureOutcome(
                isRecording: true,
                micAudioFileURL: readyURL,
                micAudioStreaming: true,
                systemAudioFileURL: nil,
                systemAudioStreaming: true,
                errorMessage: nil
            ),
            .waiting
        )

        XCTAssertEqual(
            AudioCaptureStartState.meetingCaptureOutcome(
                isRecording: true,
                micAudioFileURL: readyURL,
                micAudioStreaming: true,
                systemAudioFileURL: readyURL,
                systemAudioStreaming: true,
                errorMessage: nil
            ),
            .ready
        )

        XCTAssertEqual(
            AudioCaptureStartState.meetingCaptureOutcome(
                isRecording: true,
                micAudioFileURL: readyURL,
                micAudioStreaming: true,
                systemAudioFileURL: readyURL,
                systemAudioStreaming: true,
                errorMessage: "System audio unavailable"
            ),
            .failed("System audio unavailable")
        )
    }

    @MainActor
    func testUnusableMicContinuesWithSystemAudioTranscript() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelinePartialMicTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(
            to: micURL,
            samples: [Float](repeating: 0, count: 32_000)
        )
        try writeMonoWAV(
            to: systemURL,
            samples: alternatingSamples(amplitude: 0.08, count: 32_000)
        )

        let speakerDB = try temporarySpeakerDatabase()
        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Remote participant speaking."),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(
                    speakerId: 0,
                    start: 0,
                    end: 2,
                    embedding: [1, 0],
                    qualityScore: 0.95
                )
            ]),
            speakerStore: speakerDB,
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL
        )

        XCTAssertEqual(result.microphoneAudioOutcome, .unusable)
        XCTAssertTrue(result.micUtterances.isEmpty)
        XCTAssertEqual(result.systemUtterances.map(\.transcript), ["Remote participant speaking."])
    }

    @MainActor
    func testUnreadableSystemAudioContinuesWithMicrophoneTranscript() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineUnreadableSystemTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: alternatingSamples(amplitude: 0.08, count: 32_000))
        try Data("not an audio file".utf8).write(to: systemURL)

        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Local participant speaking."),
            diarization: PipelineStubDiarizationEngine(),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL
        )

        XCTAssertEqual(result.microphoneAudioOutcome, .usable)
        XCTAssertEqual(result.systemAudioOutcome, .unusable)
        XCTAssertEqual(result.micUtterances.map(\.transcript), ["Local participant speaking."])
        XCTAssertTrue(result.systemUtterances.isEmpty)
        XCTAssertEqual(result.duration, 2.0, accuracy: 0.01)
    }

    @MainActor
    func testMicSTTFailureContinuesWithCompletedSystemTranscript() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineMicSTTFailureTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: alternatingSamples(amplitude: 0.08, count: 32_000))
        try writeMonoWAV(to: systemURL, samples: alternatingSamples(amplitude: 0.08, count: 32_000))

        let speakerDB = try temporarySpeakerDatabase()
        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(
                transcript: "Remote participant speaking.",
                failureSource: .microphone,
                error: NSError(domain: "MicSTT", code: 17)
            ),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(
                    speakerId: 0,
                    start: 0,
                    end: 2,
                    embedding: [1, 0],
                    qualityScore: 0.95
                )
            ]),
            speakerStore: speakerDB,
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL
        )

        XCTAssertEqual(result.microphoneAudioOutcome, .unusable)
        XCTAssertTrue(result.micUtterances.isEmpty)
        XCTAssertEqual(result.systemUtterances.map(\.transcript), ["Remote participant speaking."])
    }

    @MainActor
    func testSplitMicSTTFailureDoesNotCreatePartialSpeakerProfile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSplitMicFailureTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: alternatingSamples(amplitude: 0.08, count: 32_000))
        try writeMonoWAV(to: systemURL, samples: alternatingSamples(amplitude: 0.08, count: 32_000))

        let speakerDB = try temporarySpeakerDatabase()
        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(
                transcript: "Remote participant speaking.",
                failureSource: .microphone,
                error: NSError(domain: "MicSTT", code: 18)
            ),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(
                    speakerId: 0,
                    start: 0,
                    end: 2,
                    embedding: [1, 0],
                    qualityScore: 0.95
                )
            ]),
            speakerStore: speakerDB,
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL,
            splitLocalSpeakers: true
        )

        XCTAssertEqual(result.microphoneAudioOutcome, .unusable)
        XCTAssertTrue(result.newlyCreatedMicProfileIds.isEmpty)
        XCTAssertEqual(speakerDB.allSpeakers().count, 1, "only the completed system speaker may mutate the store")
    }

    @MainActor
    func testMicDiarizationCancellationPropagatesBeforeSpeakerMutation() async throws {
        let speakerDB = try temporarySpeakerDatabase()
        var droppedSegments = 0

        do {
            _ = try await Transcription.processMicChannelWithDiarization(
                samples: alternatingSamples(amplitude: 0.08, count: 32_000),
                diarization: PipelineStubDiarizationEngine(segments: [
                    speakerSegment(speakerId: 0, start: 0, end: 2, embedding: [1, 0], qualityScore: 0.95)
                ]),
                parakeet: PipelineStubSpeechToTextEngine(
                    transcript: "unused",
                    failureSource: .microphone,
                    error: CancellationError()
                ),
                speakerDB: speakerDB,
                existingProfiles: [],
                droppedSegments: &droppedSegments,
                onProgress: nil
            )
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation is never downgraded to partial success.
        }

        XCTAssertTrue(speakerDB.allSpeakers().isEmpty)
    }

    func testSavedTranscriptResolutionExcludesUnusableMicAndMarksDegraded() {
        let resolution = TranscriptionTaskManager.savedTranscriptAudioResolution(
            microphoneURLWasProvided: true,
            microphoneOutcome: .unusable,
            healthInfo: .perfect
        )

        XCTAssertFalse(resolution.includesMicrophone)
        XCTAssertTrue(resolution.includesSystemAudio)
        XCTAssertEqual(resolution.healthInfo?.captureQuality, .degraded)
        XCTAssertEqual(resolution.healthInfo?.microphoneAudioUnusable, true)
    }

    func testSavedTranscriptResolutionExcludesUnusableSystemAndMarksMissing() {
        let resolution = TranscriptionTaskManager.savedTranscriptAudioResolution(
            microphoneURLWasProvided: true,
            microphoneOutcome: .usable,
            systemOutcome: .unusable,
            healthInfo: .perfect
        )

        XCTAssertTrue(resolution.includesMicrophone)
        XCTAssertFalse(resolution.includesSystemAudio)
        XCTAssertEqual(resolution.healthInfo?.captureQuality, .degraded)
        XCTAssertEqual(resolution.healthInfo?.systemAudioMissing, true)
    }

    func testSavedTranscriptResolutionLeavesUsableMicHealthUntouched() {
        let health = RecordingHealthInfo(
            captureQuality: .good,
            audioGaps: 1,
            deviceSwitches: 0,
            gapDescriptions: ["Recovered gap"]
        )
        let resolution = TranscriptionTaskManager.savedTranscriptAudioResolution(
            microphoneURLWasProvided: true,
            microphoneOutcome: .usable,
            healthInfo: health
        )

        XCTAssertTrue(resolution.includesMicrophone)
        XCTAssertEqual(resolution.healthInfo?.captureQuality, .good)
        XCTAssertNil(resolution.healthInfo?.microphoneAudioUnusable)
    }

    func testMergeConsecutiveUtterancesMergesSameSpeakerAndPropagatesSpeakerMetadata() {
        let secondSpeakerId = UUID()
        let merged = Transcription.mergeConsecutiveUtterances(
            [
                utterance(start: 0.0, end: 1.0, speakerId: 7, persistentSpeakerId: nil, matchSimilarity: nil, transcript: "Hello"),
                utterance(start: 1.4, end: 2.1, speakerId: 7, persistentSpeakerId: secondSpeakerId, matchSimilarity: 0.82, transcript: "there"),
            ],
            maxGap: 1.5
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].transcript, "Hello there")
        XCTAssertEqual(merged[0].persistentSpeakerId, secondSpeakerId)
        XCTAssertEqual(merged[0].matchSimilarity ?? 0, 0.82, accuracy: 0.000_1)
    }

    func testMergeConsecutiveUtterancesKeepsSeparateSegmentsAcrossChannelBoundary() {
        let merged = Transcription.mergeConsecutiveUtterances(
            [
                utterance(start: 0.0, end: 1.0, channel: 0, speakerId: 3, transcript: "Mic"),
                utterance(start: 1.1, end: 2.0, channel: 1, speakerId: 3, transcript: "System"),
            ],
            maxGap: 1.5
        )

        XCTAssertEqual(merged.count, 2)
    }

    @MainActor
    func testMicDiarizationKeepsWeakGhostSpeakerStandalone() async throws {
        let speakerDB = try temporarySpeakerDatabase()
        var droppedSegments = 0

        let result = try await Transcription.processMicChannelWithDiarization(
            samples: alternatingSamples(amplitude: 0.02, count: 47 * 16_000),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(speakerId: 7, start: 0.0, end: 35.0, embedding: [1.0, 0.0], qualityScore: 0.95),
                speakerSegment(speakerId: 6, start: 35.0, end: 47.0, embedding: unitVector(cosineToXAxis: 0.42), qualityScore: 0.20),
            ]),
            parakeet: PipelineStubSpeechToTextEngine(transcript: "spoken words"),
            speakerDB: speakerDB,
            existingProfiles: [],
            droppedSegments: &droppedSegments,
            onProgress: nil
        )

        XCTAssertEqual(droppedSegments, 0)
        XCTAssertEqual(Set(result.utterances.map(\.speakerId)), [6, 7])
        XCTAssertEqual(result.speakerContexts.count, 2)
        XCTAssertEqual(speakerDB.allSpeakers().count, 2)
    }

    @MainActor
    func testMicDiarizationStillMergesStrongGhostSpeakerMatch() async throws {
        let speakerDB = try temporarySpeakerDatabase()
        var droppedSegments = 0

        let result = try await Transcription.processMicChannelWithDiarization(
            samples: alternatingSamples(amplitude: 0.02, count: 47 * 16_000),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(speakerId: 7, start: 0.0, end: 35.0, embedding: [1.0, 0.0], qualityScore: 0.95),
                speakerSegment(speakerId: 6, start: 35.0, end: 47.0, embedding: unitVector(cosineToXAxis: 0.78), qualityScore: 0.20),
            ]),
            parakeet: PipelineStubSpeechToTextEngine(transcript: "spoken words"),
            speakerDB: speakerDB,
            existingProfiles: [],
            droppedSegments: &droppedSegments,
            onProgress: nil
        )

        XCTAssertEqual(droppedSegments, 0)
        XCTAssertEqual(Set(result.utterances.map(\.speakerId)), [7])
        XCTAssertEqual(result.speakerContexts.count, 1)
        XCTAssertEqual(speakerDB.allSpeakers().count, 1)
    }

    @MainActor
    func testMicDiarizationKeepsGhostSpeakerStandaloneWhenNoNonGhostTargetExists() async throws {
        let speakerDB = try temporarySpeakerDatabase()
        var droppedSegments = 0

        let result = try await Transcription.processMicChannelWithDiarization(
            samples: alternatingSamples(amplitude: 0.02, count: 24 * 16_000),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(speakerId: 6, start: 0.0, end: 12.0, embedding: [1.0, 0.0], qualityScore: 0.20),
                speakerSegment(speakerId: 7, start: 12.0, end: 24.0, embedding: [0.0, 1.0], qualityScore: 0.20),
            ]),
            parakeet: PipelineStubSpeechToTextEngine(transcript: "spoken words"),
            speakerDB: speakerDB,
            existingProfiles: [],
            droppedSegments: &droppedSegments,
            onProgress: nil
        )

        XCTAssertEqual(droppedSegments, 0)
        XCTAssertEqual(Set(result.utterances.map(\.speakerId)), [6, 7])
        XCTAssertEqual(result.speakerContexts.count, 2)
        XCTAssertEqual(speakerDB.allSpeakers().count, 2)
    }

    // MARK: - Last-chance speech sweep

    /// 0.6s of sound, 0.7s of silence, repeated: rises and falls like
    /// speech, with gaps long enough for `detectSpeechSegments` to split on.
    private func speechLikeBursts(amplitude: Float, seconds: Double) -> [Float] {
        let burst = alternatingSamples(amplitude: amplitude, count: 9_600)
        let gap = [Float](repeating: 0, count: 11_200)
        var samples: [Float] = []
        while samples.count < Int(seconds * 16_000) {
            samples += burst + gap
        }
        return Array(samples.prefix(Int(seconds * 16_000)))
    }

    @MainActor
    func testSweepRecoversSystemSpeechTheDiarizerMissed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSweepSystemTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: [Float](repeating: 0, count: 64_000))
        try writeMonoWAV(to: systemURL, samples: speechLikeBursts(amplitude: 0.03, seconds: 4))

        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Quiet remote voice."),
            diarization: PipelineStubDiarizationEngine(segments: []),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(micURL: micURL, systemURL: systemURL)

        XCTAssertFalse(result.systemUtterances.isEmpty, "the diarizer found no one, but the call audio clearly rose and fell")
        // Bursts 0.7s apart are merged into one utterance, so the recovered
        // text repeats the stub's phrase once per burst.
        XCTAssertTrue(result.systemUtterances.allSatisfy { $0.transcript.contains("Quiet remote voice.") })
        XCTAssertEqual(Set(result.systemUtterances.map(\.speakerId)), [Transcription.lastChanceSystemSpeakerId])
        XCTAssertTrue(result.systemSpeakerContexts.isEmpty, "recovered words must not be pinned on a diarized voice")
    }

    @MainActor
    func testSweepRecoversMicSpeechWhenTheSplitMicDiarizerFindsNone() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSweepMicTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: speechLikeBursts(amplitude: 0.05, seconds: 4))
        try writeMonoWAV(to: systemURL, samples: [Float](repeating: 0, count: 64_000))

        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Local participant speaking."),
            diarization: PipelineStubDiarizationEngine(error: DiarizationResultError.noSpeechDetected),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        // Before: the mic diarizer's "no speech" ended the whole meeting as
        // "No speech found", even with a loud mic track.
        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL,
            splitLocalSpeakers: true
        )

        XCTAssertEqual(result.microphoneAudioOutcome, .usable)
        XCTAssertFalse(result.micUtterances.isEmpty)
        // Bursts 0.7s apart are merged into one utterance.
        XCTAssertTrue(result.micUtterances.allSatisfy { $0.transcript.contains("Local participant speaking.") })
        XCTAssertTrue(result.micSpeakerContexts.isEmpty)
    }

    @MainActor
    func testSweepDropsNoiseThatSTTReadsAsAFiller() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSweepFillerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: [Float](repeating: 0, count: 64_000))
        // Bursty sound (typing, dings) passes the modulation gate on purpose.
        try writeMonoWAV(to: systemURL, samples: speechLikeBursts(amplitude: 0.03, seconds: 4))

        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Mm."),
            diarization: PipelineStubDiarizationEngine(segments: []),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        do {
            _ = try await transcription.transcribeMultichannel(micURL: micURL, systemURL: systemURL)
            XCTFail("A meeting that only produced \"Mm.\" must not save as a transcript")
        } catch PipelineError.noSpeechDetected {
            // Expected: filler-only recovery is dropped.
        }
    }

    func testRecoveredWordsNeedMoreThanFillersOrOneWord() {
        func utterances(_ texts: [String]) -> [TranscriptionUtterance] {
            texts.map {
                TranscriptionUtterance(
                    start: 0, end: 1, channel: 1, speakerId: 1,
                    persistentSpeakerId: nil, matchSimilarity: nil, transcript: $0
                )
            }
        }
        XCTAssertFalse(Transcription.lastChanceRecoveredEnoughWords(utterances(["Mm.", "Uh, hmm."])))
        XCTAssertFalse(Transcription.lastChanceRecoveredEnoughWords(utterances(["Yeah."])))
        XCTAssertTrue(Transcription.lastChanceRecoveredEnoughWords(utterances(["Can you", "hear me?"])))
        XCTAssertTrue(Transcription.lastChanceRecoveredEnoughWords(utterances(["Um, I don't know."])))
    }

    @MainActor
    func testSplitMicSweepRecoversRoomVoicesEvenWhenTheCallSideHasWords() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSweepSplitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: speechLikeBursts(amplitude: 0.05, seconds: 4))
        try writeMonoWAV(to: systemURL, samples: speechLikeBursts(amplitude: 0.05, seconds: 4))

        // First call: the call side has one speaker. Second call: the mic
        // diarizer finds no one.
        let diarization = SequencedDiarizationEngine(results: [
            .success([speakerSegment(speakerId: 0, start: 0, end: 4, embedding: [1, 0], qualityScore: 0.95)]),
            .failure(DiarizationResultError.noSpeechDetected),
        ])
        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(
                transcript: "Words from both sides.",
                micTranscript: "And a few from the room too."
            ),
            diarization: diarization,
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL,
            splitLocalSpeakers: true
        )

        XCTAssertFalse(result.systemUtterances.isEmpty)
        XCTAssertFalse(result.micUtterances.isEmpty, "voices in the room must not be dropped because the call side had words")
        XCTAssertEqual(result.microphoneAudioOutcome, .usable)
    }

    @MainActor
    func testSplitMicWithNothingRecoverableIsMarkedUnusable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSweepSplitEmptyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        // Steady signal: a working mic, but nothing that rises and falls.
        try writeMonoWAV(to: micURL, samples: alternatingSamples(amplitude: 0.05, count: 64_000))
        try writeMonoWAV(to: systemURL, samples: speechLikeBursts(amplitude: 0.05, seconds: 4))

        let diarization = SequencedDiarizationEngine(results: [
            .success([speakerSegment(speakerId: 0, start: 0, end: 4, embedding: [1, 0], qualityScore: 0.95)]),
            .failure(DiarizationResultError.noSpeechDetected),
        ])
        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Remote participant speaking."),
            diarization: diarization,
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        let result = try await transcription.transcribeMultichannel(
            micURL: micURL,
            systemURL: systemURL,
            splitLocalSpeakers: true
        )

        XCTAssertFalse(result.systemUtterances.isEmpty)
        XCTAssertTrue(result.micUtterances.isEmpty)
        XCTAssertEqual(
            result.microphoneAudioOutcome, .unusable,
            "the saved transcript must say the mic gave nothing, not list a healthy mic with no lines"
        )
    }

    @MainActor
    func testSweepSkipsSteadyTracksAndStillReportsNoSpeech() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineSweepSteadyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let micURL = root.appendingPathComponent("mic.wav")
        let systemURL = root.appendingPathComponent("system.wav")
        try writeMonoWAV(to: micURL, samples: [Float](repeating: 0, count: 64_000))
        // Constant level with no pauses: hum, not a voice.
        try writeMonoWAV(to: systemURL, samples: alternatingSamples(amplitude: 0.05, count: 64_000))

        let transcription = Transcription(
            speechToText: PipelineStubSpeechToTextEngine(transcript: "Should never be asked."),
            diarization: PipelineStubDiarizationEngine(segments: []),
            speakerStore: try temporarySpeakerDatabase(),
            speakerClipsDirectory: root.appendingPathComponent("clips")
        )

        do {
            _ = try await transcription.transcribeMultichannel(micURL: micURL, systemURL: systemURL)
            XCTFail("A steady track with no speaker must still end as no speech")
        } catch PipelineError.noSpeechDetected {
            // Expected: the sweep never sent the hum to STT.
        }
    }

    func testDetectSpeechSegmentsSplitsOnLongSilence() {
        let voiced = [Float](repeating: 0.2, count: 16_000)
        let silence = [Float](repeating: 0.0, count: 8_000)
        let samples = voiced + silence + voiced

        let segments = Transcription.detectSpeechSegments(samples: samples, sampleRate: 16_000)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].start, 0.0, accuracy: 0.02)
        XCTAssertEqual(segments[0].end, 1.0, accuracy: 0.05)
        XCTAssertEqual(segments[1].start, 1.5, accuracy: 0.05)
        XCTAssertEqual(segments[1].end, 2.5, accuracy: 0.05)
    }

    func testDetectSpeechSegmentsFindsAttenuatedSpeechBelowOldFixedThreshold() {
        let voiced = alternatingSamples(amplitude: 0.006, count: 16_000)
        let silence = [Float](repeating: 0.0, count: 8_000)
        let samples = voiced + silence + voiced

        let segments = Transcription.detectSpeechSegments(samples: samples, sampleRate: 16_000)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].start, 0.0, accuracy: 0.02)
        XCTAssertEqual(segments[0].end, 1.0, accuracy: 0.05)
        XCTAssertEqual(segments[1].start, 1.5, accuracy: 0.05)
        XCTAssertEqual(segments[1].end, 2.5, accuracy: 0.05)
    }

    func testDetectSpeechSegmentsDoesNotRaiseThresholdAboveLegacyValue() {
        let voiced = alternatingSamples(amplitude: 0.011, count: 16_000)
        let silence = [Float](repeating: 0.0, count: 8_000)
        let samples = voiced + silence + voiced

        let segments = Transcription.detectSpeechSegments(samples: samples, sampleRate: 16_000)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].start, 0.0, accuracy: 0.02)
        XCTAssertEqual(segments[0].end, 1.0, accuracy: 0.05)
        XCTAssertEqual(segments[1].start, 1.5, accuracy: 0.05)
        XCTAssertEqual(segments[1].end, 2.5, accuracy: 0.05)
    }

    func testDetectSpeechSegmentsFallsBackToWholeTrackForSilentInput() {
        let samples = [Float](repeating: 0.0, count: 16_000)

        let segments = Transcription.detectSpeechSegments(samples: samples, sampleRate: 16_000)

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].start, 0.0, accuracy: 0.000_1)
        XCTAssertEqual(segments[0].end, 1.0, accuracy: 0.000_1)
    }

    func testDetectSpeechSegmentsRejectsInvalidSampleRates() {
        let samples = alternatingSamples(amplitude: 0.02, count: 16_000)

        for sampleRate in [Double.nan, Double.infinity, -Double.infinity, 0.0, 7_999.0, 384_001.0] {
            XCTAssertEqual(
                Transcription.detectSpeechSegments(samples: samples, sampleRate: sampleRate).count,
                0
            )
        }
    }

    func testAudioSignalRecoveryNormalizesQuietSpeechCandidate() {
        var samples = [Float](repeating: 0.0, count: 64_000)
        let quietSpeech = alternatingSamples(amplitude: 0.008, count: 24_000)
        samples.replaceSubrange(20_000..<44_000, with: quietSpeech)

        let analysis = AudioSignalRecovery.analyze(samples: samples, sampleRate: 16_000)
        let normalized = AudioSignalRecovery.normalizeForSpeech(
            samples: samples,
            sampleRate: 16_000,
            analysis: analysis
        )

        XCTAssertTrue(analysis.hasSpeechCandidate)
        XCTAssertTrue(normalized.wasNormalized)
        XCTAssertEqual(normalized.samples.count, samples.count)
        XCTAssertGreaterThan(normalized.samples.map(abs).max() ?? 0, analysis.peak)

        AudioSignalRecovery.normalizeForSpeechInPlace(samples: &samples, sampleRate: 16_000, analysis: analysis)
        XCTAssertEqual(samples, normalized.samples)
    }

    func testAudioSignalRecoveryDoesNotNormalizeSilence() {
        let samples = [Float](repeating: 0.0, count: 16_000)

        let analysis = AudioSignalRecovery.analyze(samples: samples, sampleRate: 16_000)
        let normalized = AudioSignalRecovery.normalizeForSpeech(
            samples: samples,
            sampleRate: 16_000,
            analysis: analysis
        )

        XCTAssertFalse(analysis.hasSpeechCandidate)
        XCTAssertFalse(normalized.wasNormalized)
        XCTAssertEqual(normalized.samples, samples)
    }

    func testAudioSignalRecoveryRejectsInvalidSampleRates() {
        let samples = alternatingSamples(amplitude: 0.02, count: 16_000)

        for sampleRate in [Double.nan, Double.infinity, -Double.infinity, 0.0, 7_999.0, 384_001.0] {
            let analysis = AudioSignalRecovery.analyze(samples: samples, sampleRate: sampleRate)

            XCTAssertEqual(analysis.durationSeconds, 0)
            XCTAssertFalse(analysis.hasSpeechCandidate)
        }
    }

    func testAudioSignalRecoveryNormalizesAttenuatedSpeechBelowLegacyGate() {
        // Issue #500 reproduction: WebRTC attenuation in Safari/Firefox can
        // pull mic peaks below the old hasSpeechCandidate gate (peak >= 0.004),
        // and the previous normalizer short-circuited to gain=1.0 on exactly
        // this case. Now we should still apply gain.
        var samples = [Float](repeating: 0.0, count: 64_000)
        let attenuatedSpeech = alternatingSamples(amplitude: 0.002, count: 24_000)
        samples.replaceSubrange(20_000..<44_000, with: attenuatedSpeech)

        let analysis = AudioSignalRecovery.analyze(samples: samples, sampleRate: 16_000)
        let normalized = AudioSignalRecovery.normalizeForSpeech(
            samples: samples,
            sampleRate: 16_000,
            analysis: analysis
        )

        XCTAssertFalse(analysis.hasSpeechCandidate, "Peak 0.002 must remain below the legacy candidate threshold")
        XCTAssertTrue(normalized.wasNormalized, "Attenuated speech should still be amplified")
        XCTAssertGreaterThan(normalized.gain, 1.0)
        XCTAssertLessThanOrEqual(normalized.gain, 12.0)
        XCTAssertGreaterThan(normalized.samples.map(abs).max() ?? 0, analysis.peak)
    }

    func testQuietWebRTCMicSegmentIsPreparedForTranscription() {
        var samples = [Float](repeating: 0.0, count: 64_000)
        let quietSpeech = alternatingSamples(amplitude: 0.006, count: 24_000)
        samples.replaceSubrange(20_000..<44_000, with: quietSpeech)

        let segments = Transcription.detectSpeechSegments(samples: samples, sampleRate: 16_000)
        let prepared = Transcription.prepareMicSegmentForTranscription(
            samples: samples,
            sampleRate: 16_000
        )

        XCTAssertFalse(segments.isEmpty, "Quiet issue #500-style mic speech should still be segmented")
        XCTAssertNotNil(prepared, "Quiet issue #500-style mic speech should still reach Parakeet")
        XCTAssertGreaterThan(prepared?.gain ?? 1, 1, "Prepared mic speech should be normalized before STT")
        XCTAssertGreaterThan(
            prepared?.samples.map(abs).max() ?? 0,
            samples.map(abs).max() ?? 0,
            "Prepared mic speech should be louder than the captured quiet segment"
        )
    }

    func testPrepareMicSegmentPadsShortQuietSpeechForParakeet() {
        let samples = alternatingSamples(amplitude: 0.006, count: 8_000)

        let prepared = Transcription.prepareMicSegmentForTranscription(
            samples: samples,
            sampleRate: 16_000
        )

        XCTAssertNotNil(prepared)
        XCTAssertEqual(prepared?.samples.count, 16_000)
        XCTAssertEqual(prepared?.paddedSampleCount, 8_000)
        XCTAssertGreaterThan(prepared?.gain ?? 1, 1)
    }

    func testPrepareMicSegmentSkipsShortSilenceInsteadOfPaddingNoise() {
        let samples = [Float](repeating: 0.0, count: 8_000)

        let prepared = Transcription.prepareMicSegmentForTranscription(
            samples: samples,
            sampleRate: 16_000
        )

        XCTAssertNil(prepared)
    }

    func testPrepareMicSegmentRejectsInvalidSampleRates() {
        let samples = alternatingSamples(amplitude: 0.02, count: 16_000)

        for sampleRate in [Double.nan, Double.infinity, -Double.infinity, 0.0, 7_999.0, 384_001.0] {
            XCTAssertNil(
                Transcription.prepareMicSegmentForTranscription(samples: samples, sampleRate: sampleRate)
            )
        }
    }

    func testAudioResamplerRejectsUnsafeSliceMath() {
        let samples = [Float](repeating: 0.1, count: 16_000)

        XCTAssertEqual(
            AudioResampler.resample(samples, from: Double.infinity, to: 16_000),
            samples
        )
        XCTAssertEqual(
            AudioResampler.resample(samples, from: 48_000, to: Double.nan),
            samples
        )
        XCTAssertEqual(
            AudioResampler.extractSlice(from: samples, sampleRate: Double.infinity, startTime: 0, endTime: 1),
            []
        )
        XCTAssertEqual(
            AudioResampler.extractSlice(from: samples, sampleRate: 16_000, startTime: Double.nan, endTime: 1),
            []
        )
        XCTAssertEqual(
            AudioResampler.extractSlice(from: samples, sampleRate: 16_000, startTime: 0, endTime: Double.greatestFiniteMagnitude),
            []
        )
    }

    // Review analytics: the ungated best named candidate rides along on the
    // context without changing what the matcher decided.
    private func namedProfile(_ name: String, embedding: [Float], callCount: Int) -> SpeakerProfile {
        SpeakerProfile(id: UUID(), displayName: name, nameSource: "user_manual", embedding: embedding,
                       firstSeen: Date(), lastSeen: Date(), callCount: callCount, confidence: 1, disputeCount: 0)
    }

    @MainActor
    func testTopNamedCandidateIsReportedWhenTheMaturityGateRejectsTheRightPerson() async throws {
        let speakerDB = try temporarySpeakerDatabase()
        var droppedSegments = 0
        // A new person on their first meetings: 0.90 clears the one-segment floor
        // (0.85) but not the immature bar (0.85 + 0.08), so the matcher says no.
        let grace = namedProfile("Grace Kim", embedding: [1.0, 0.0], callCount: 1)
        let unnamed = SpeakerProfile(id: UUID(), displayName: nil, nameSource: nil, embedding: [1.0, 0.0],
                                     firstSeen: Date(), lastSeen: Date(), callCount: 9, confidence: 1, disputeCount: 1)
        let result = try await Transcription.processMicChannelWithDiarization(
            samples: alternatingSamples(amplitude: 0.02, count: 35 * 16_000),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(speakerId: 7, start: 0.0, end: 35.0, embedding: unitVector(cosineToXAxis: 0.90), qualityScore: 0.95),
            ]),
            parakeet: PipelineStubSpeechToTextEngine(transcript: "spoken words"),
            speakerDB: speakerDB,
            existingProfiles: [grace, unnamed],
            droppedSegments: &droppedSegments,
            onProgress: nil
        )

        let context = try XCTUnwrap(result.speakerContexts["7"])
        XCTAssertNil(context.matchedProfileSnapshot, "the gate still rejects the match")
        XCTAssertNil(context.matchSimilarity)
        XCTAssertNotEqual(context.persistentSpeakerId, grace.id, "a new profile is still created")
        XCTAssertEqual(speakerDB.allSpeakers().count, 1)
        XCTAssertEqual(context.topNamedProfileId, grace.id, "but the right person was ranked first")
        XCTAssertEqual(context.topNamedSimilarity ?? 0, 0.90, accuracy: 0.001)
    }

    @MainActor
    func testTopNamedCandidateMatchesTheWinnerWhenTheMatcherNamesThem() async throws {
        let speakerDB = try temporarySpeakerDatabase()
        var droppedSegments = 0
        let grace = namedProfile("Grace Kim", embedding: [1.0, 0.0], callCount: 9)
        let robin = namedProfile("Robin Vale", embedding: [0.0, 1.0], callCount: 9)
        let result = try await Transcription.processMicChannelWithDiarization(
            samples: alternatingSamples(amplitude: 0.02, count: 35 * 16_000),
            diarization: PipelineStubDiarizationEngine(segments: [
                speakerSegment(speakerId: 7, start: 0.0, end: 35.0, embedding: unitVector(cosineToXAxis: 0.95), qualityScore: 0.95),
            ]),
            parakeet: PipelineStubSpeechToTextEngine(transcript: "spoken words"),
            speakerDB: speakerDB,
            existingProfiles: [grace, robin],
            droppedSegments: &droppedSegments,
            onProgress: nil
        )
        let context = try XCTUnwrap(result.speakerContexts["7"])
        XCTAssertEqual(context.matchedProfileSnapshot?.id, grace.id)
        XCTAssertEqual(context.persistentSpeakerId, grace.id)
        XCTAssertEqual(context.topNamedProfileId, grace.id)
    }

    func testBestNamedCandidateIgnoresGatesButNotNamesOrDimensions() {
        let grace = namedProfile("Grace Kim", embedding: [1.0, 0.0], callCount: 0)
        var disputed = namedProfile("Robin Vale", embedding: [0.98, 0.2], callCount: 9)
        disputed.disputeCount = 3
        let unnamed = SpeakerProfile(id: UUID(), displayName: " ", nameSource: nil, embedding: [1.0, 0.0],
                                     firstSeen: Date(), lastSeen: Date(), callCount: 9, confidence: 1, disputeCount: 0)
        let otherDimension = namedProfile("Sam Lee", embedding: [1.0, 0.0, 0.0], callCount: 9)
        let candidate: [Float] = [1.0, 0.0]
        let profiles = [disputed, unnamed, otherDimension, grace]
        XCTAssertEqual(Transcription.bestNamedCandidate(candidate, profiles: profiles)?.profileId, grace.id)
        XCTAssertNil(Transcription.bestNamedCandidate([], profiles: profiles))
        XCTAssertNil(Transcription.bestNamedCandidate(candidate, profiles: [unnamed, otherDimension]))
        // A pure read: the matcher's answer is the same before and after asking.
        let before = Transcription.matchAgainstProfiles(candidate, profiles: profiles, threshold: 0.7)
        _ = Transcription.bestNamedCandidate(candidate, profiles: profiles)
        let after = Transcription.matchAgainstProfiles(candidate, profiles: profiles, threshold: 0.7)
        XCTAssertEqual(before?.profileId, after?.profileId)
        XCTAssertEqual(before?.similarity, after?.similarity)
        XCTAssertEqual(before?.secondBestSimilarity, after?.secondBestSimilarity)
    }

    func testReviewRowsCarryTheirOwnChannelsTopCandidateAndRecognizedVoicesAreOnePerVoice() {
        let grace = UUID(), robin = UUID()
        var system = ChannelSpeakerContext(persistentSpeakerId: UUID(), sessionEmbedding: nil,
                                           matchedProfileSnapshot: nil, matchSimilarity: nil)
        system.topNamedProfileId = grace
        system.topNamedSimilarity = 0.81
        let entries = [
            SpeakerNamingEntry(id: UUID(), diarizerSpeakerId: "0", channel: .system, clipURL: URL(fileURLWithPath: "/tmp/a.wav"),
                               sampleText: "", currentName: nil, matchSimilarity: nil, needsNaming: true, needsConfirmation: false),
            SpeakerNamingEntry(id: UUID(), diarizerSpeakerId: "0", channel: .mic, clipURL: URL(fileURLWithPath: "/tmp/b.wav"),
                               sampleText: "", currentName: nil, matchSimilarity: nil, needsNaming: true, needsConfirmation: false),
        ]
        let carried = TranscriptionTaskManager.withTopNamedCandidates(entries, channel: .system, contexts: ["0": system])
        XCTAssertEqual(carried[0].topNamedProfileId, grace)
        XCTAssertEqual(carried[0].topNamedSimilarity, 0.81)
        XCTAssertNil(carried[1].topNamedProfileId, "a mic row with the same diarizer id is a different voice")

        let voices = TranscriptionTaskManager.recognizedVoices([
            (speakerId: "1", channel: .system, profileId: grace),
            (speakerId: "2", channel: .system, profileId: grace),
            (speakerId: "1", channel: .system, profileId: grace),
            (speakerId: "1", channel: .mic, profileId: robin),
        ])
        XCTAssertEqual(voices.map(\.profileId), [grace, grace, robin], "one per voice, not one per name")
        // Auto-accepts are collected before the after-meeting duplicate merge:
        // a profile absorbed since (old -> grace, chained) reports its survivor.
        let old = UUID(), older = UUID()
        let survivors = [older: old, old: grace]
        let remapped = TranscriptionTaskManager.recognizedVoices(
            [(speakerId: "3", channel: .system, profileId: older)], survivor: { survivors[$0] }
        )
        XCTAssertEqual(remapped.map(\.profileId), [grace])
        let cycle = [grace: robin, robin: grace]
        XCTAssertEqual(TranscriptionTaskManager.finalSurvivor(of: grace, survivor: { cycle[$0] }), robin, "a cycle stops")
        // The matcher ranked its top candidate before the duplicate merge too.
        var ranked = system
        ranked.topNamedProfileId = older
        let followed = TranscriptionTaskManager.withTopNamedCandidates(
            entries, channel: .system, contexts: ["0": ranked], survivor: { survivors[$0] }
        )
        XCTAssertEqual(followed[0].topNamedProfileId, grace, "the top candidate is reported under the id it is saved as now")
    }

    private func alternatingSamples(amplitude: Float, count: Int) -> [Float] {
        (0..<count).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
    }

    private func unitVector(cosineToXAxis: Float) -> [Float] {
        let y = sqrt(max(0, 1 - (cosineToXAxis * cosineToXAxis)))
        return [cosineToXAxis, y]
    }

    private func speakerSegment(
        speakerId: Int,
        start: Double,
        end: Double,
        embedding: [Float],
        qualityScore: Float
    ) -> SpeakerSegment {
        SpeakerSegment(
            speakerId: speakerId,
            startTime: start,
            endTime: end,
            embedding: embedding,
            qualityScore: qualityScore
        )
    }

    private func temporarySpeakerDatabase() throws -> SpeakerDatabase {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionPipelineHelpersTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return SpeakerDatabase(path: root.appendingPathComponent("speakers.sqlite").path)
    }

    private func writeMonoWAV(to url: URL, samples: [Float], sampleRate: Double = 16_000) throws {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        )!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData?[0] else {
            XCTFail("Could not create mono audio buffer")
            return
        }
        samples.withUnsafeBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else { return }
            channel.update(from: baseAddress, count: samples.count)
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }

    private func utterance(
        start: Double,
        end: Double,
        channel: Int = 1,
        speakerId: Int,
        persistentSpeakerId: UUID? = nil,
        matchSimilarity: Double? = nil,
        transcript: String
    ) -> TranscriptionUtterance {
        TranscriptionUtterance(
            start: start,
            end: end,
            channel: channel,
            speakerId: speakerId,
            persistentSpeakerId: persistentSpeakerId,
            matchSimilarity: matchSimilarity,
            transcript: transcript
        )
    }
}

@available(macOS 14.0, *)
@MainActor
private final class PipelineStubSpeechToTextEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private let transcript: String
    /// What the mic says, when it should differ from the call (identical
    /// words at the same time read as speaker echo and are removed).
    private let micTranscript: String?
    private let failureSource: AudioSource?
    private let error: Error?

    init(
        transcript: String,
        micTranscript: String? = nil,
        failureSource: AudioSource? = nil,
        error: Error? = nil
    ) {
        self.transcript = transcript
        self.micTranscript = micTranscript
        self.failureSource = failureSource
        self.error = error
    }

    func initialize() async {
        isReady = true
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        if source == failureSource, let error {
            throw error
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
private final class LanguageTrackingEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    var usesRepresentativeLanguageSamples = true
    var resolutions = 0
    var windows = 0
    var contexts: [TranscriptionLanguageContext] = []
    var sources: [AudioSource] = []
    func initialize() async { }
    func cleanup() { }
    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        XCTFail("Pipeline bypassed immutable language context")
        return "wrong entrypoint"
    }
    func resolveLanguage(representativeSamples: [[Float]], selection: TranscriptionLanguageSelection) async throws -> TranscriptionLanguageContext {
        resolutions += 1
        windows = representativeSamples.count
        if case .explicit(let code) = selection {
            return .init(selection: selection, languageCode: code, resolution: .explicit)
        }
        return .init(selection: selection, languageCode: "fi", resolution: .detected)
    }
    func transcribeSegment(samples: [Float], source: AudioSource, language: TranscriptionLanguageContext) async throws -> String {
        contexts.append(language)
        sources.append(source)
        return "Synthetic test words"
    }
}

@available(macOS 14.0, *)
@MainActor
private final class PipelineStubDiarizationEngine: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private let segments: [SpeakerSegment]
    private let error: Error?

    init(segments: [SpeakerSegment] = [], error: Error? = nil) {
        self.segments = segments
        self.error = error
    }

    func initialize() async {
        isReady = true
    }

    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] {
        if let error { throw error }
        return segments
    }

    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] {
        if let error { throw error }
        return segments
    }

    func cleanup() {
        isReady = false
    }
}

@available(macOS 14.0, *)
@MainActor
private final class SequencedDiarizationEngine: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private var results: [Result<[SpeakerSegment], Error>]

    init(results: [Result<[SpeakerSegment], Error>]) {
        self.results = results
    }

    func initialize() async {
        isReady = true
    }

    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] {
        try next()
    }

    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] {
        try next()
    }

    func cleanup() {
        isReady = false
    }

    private func next() throws -> [SpeakerSegment] {
        guard !results.isEmpty else { return [] }
        return try results.removeFirst().get()
    }
}
