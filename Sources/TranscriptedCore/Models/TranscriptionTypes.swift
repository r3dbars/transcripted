// TranscriptionTypes.swift
// Engine-agnostic types for the local transcription and diarization pipeline.

import Foundation

/// A single utterance in the transcript (one speaker saying something)
public struct TranscriptionUtterance: Sendable {
    public let start: Double           // seconds
    public let end: Double             // seconds
    public let channel: Int            // 0 = mic, 1 = system
    public let speakerId: Int          // from diarization (0 for mic unless multiple mic speakers)
    public let persistentSpeakerId: UUID?  // from SpeakerDatabase (nil if not matched)
    public let matchSimilarity: Double?    // cosine similarity from SpeakerDatabase match (nil if new/unmatched)
    public let transcript: String      // text from Parakeet

    public init(
        start: Double,
        end: Double,
        channel: Int,
        speakerId: Int,
        persistentSpeakerId: UUID?,
        matchSimilarity: Double?,
        transcript: String
    ) {
        self.start = start
        self.end = end
        self.channel = channel
        self.speakerId = speakerId
        self.persistentSpeakerId = persistentSpeakerId
        self.matchSimilarity = matchSimilarity
        self.transcript = transcript
    }
}

/// Complete transcription result from the local pipeline
public struct TranscriptionResult: Sendable {
    public enum MicrophoneAudioOutcome: String, Sendable, Equatable {
        /// A microphone track was supplied and passed the sustained-signal gate.
        case usable
        /// The flow intentionally had no microphone track (for example import).
        case notProvided = "not_provided"
        /// A track existed, but it could not be decoded or had no usable signal.
        /// System audio may still produce a valid partial transcript.
        case unusable
    }

    public enum SystemAudioOutcome: String, Sendable, Equatable {
        /// A system track was supplied and contained enough decoded audio.
        case usable
        /// The flow intentionally had no system track (for example mic-only recovery).
        case notProvided = "not_provided"
        /// A track existed, but it could not be decoded or was too short to use.
        /// Microphone audio may still produce a valid partial transcript.
        case unusable
    }

    public let micUtterances: [TranscriptionUtterance]
    public let systemUtterances: [TranscriptionUtterance]
    public let systemSpeakerContexts: [String: ChannelSpeakerContext]
    public let micSpeakerContexts: [String: ChannelSpeakerContext]
    public let newlyCreatedMicProfileIds: Set<UUID>
    public let duration: TimeInterval
    public let processingTime: TimeInterval
    public let droppedSegments: Int
    public let microphoneAudioOutcome: MicrophoneAudioOutcome
    public let systemAudioOutcome: SystemAudioOutcome
    public let languageContext: TranscriptionLanguageContext?
    /// What diarized this meeting, or nil when no diarizer ran (for example a
    /// mic-only meeting without local speaker split).
    public let diarization: DiarizationRunDescriptor?

    public init(
        micUtterances: [TranscriptionUtterance],
        systemUtterances: [TranscriptionUtterance],
        systemSpeakerContexts: [String: ChannelSpeakerContext] = [:],
        micSpeakerContexts: [String: ChannelSpeakerContext] = [:],
        newlyCreatedMicProfileIds: Set<UUID> = [],
        duration: TimeInterval,
        processingTime: TimeInterval,
        droppedSegments: Int = 0,
        microphoneAudioOutcome: MicrophoneAudioOutcome = .usable,
        systemAudioOutcome: SystemAudioOutcome = .usable,
        languageContext: TranscriptionLanguageContext? = nil,
        diarization: DiarizationRunDescriptor? = nil
    ) {
        self.micUtterances = micUtterances
        self.systemUtterances = systemUtterances
        self.systemSpeakerContexts = systemSpeakerContexts
        self.micSpeakerContexts = micSpeakerContexts
        self.newlyCreatedMicProfileIds = newlyCreatedMicProfileIds
        self.duration = duration
        self.processingTime = processingTime
        self.droppedSegments = droppedSegments
        self.microphoneAudioOutcome = microphoneAudioOutcome
        self.systemAudioOutcome = systemAudioOutcome
        self.languageContext = languageContext
        self.diarization = diarization
    }

    /// All utterances merged and sorted by start time
    public var allUtterances: [TranscriptionUtterance] {
        (micUtterances + systemUtterances).sorted { $0.start < $1.start }
    }

    public var micUtteranceCount: Int { micUtterances.count }
    public var systemUtteranceCount: Int { systemUtterances.count }

    /// Word count estimates (`TranscriptWordCount`: whitespace, or the
    /// system word breaker for scripts written without spaces)
    public var micWordCount: Int {
        micUtterances.reduce(0) { $0 + TranscriptWordCount.count($1.transcript) }
    }

    public var systemWordCount: Int {
        systemUtterances.reduce(0) { $0 + TranscriptWordCount.count($1.transcript) }
    }

    /// Unique speaker IDs in system audio
    public var systemSpeakerIds: Set<String> {
        Set(systemUtterances.map { String($0.speakerId) })
    }

    /// Unique speaker IDs in mic audio (only meaningful when mic diarization ran)
    public var micSpeakerIds: Set<String> {
        Set(micUtterances.map { String($0.speakerId) })
    }

    /// Speaker count per channel
    public var micSpeakerCount: Int {
        Set(micUtterances.map { $0.speakerId }).count
    }

    public var systemSpeakerCount: Int {
        Set(systemUtterances.map { $0.speakerId }).count
    }

    /// Persistent speaker IDs that appeared in utterances, across both channels.
    /// Profiles are looked up separately via SpeakerDatabase.
    public var persistentSpeakerIds: Set<UUID> {
        Set((systemUtterances + micUtterances).compactMap { $0.persistentSpeakerId })
    }

    /// Persistent speaker IDs seen only on the mic channel this run.
    public var micPersistentSpeakerIds: Set<UUID> {
        Set(micUtterances.compactMap { $0.persistentSpeakerId })
    }
}

// MARK: - Pipeline Errors

/// Typed errors for the transcription pipeline.
/// Replaces stringly-typed NSError so retry logic can make structured decisions.
public enum PipelineError: LocalizedError {
    // Audio errors (permanent — bad data won't improve on retry)
    case emptyAudioFile
    case microphoneAudioUnusable
    case noSpeechDetected
    case recordingTooShort(duration: TimeInterval)
    case invalidAudioFormat(detail: String)

    // Permission errors (permanent until user acts)
    case missingSystemAudio

    // Model errors (transient — reload may fix)
    case modelNotLoaded(model: String)
    case modelInferenceFailed(model: String, underlying: String)

    // Storage errors (transient — disk space may free up)
    case saveFailed(detail: String)

    // Wrapped unknown error (transient by default)
    case unknown(underlying: String)

    public var errorDescription: String? {
        switch self {
        case .emptyAudioFile:
            return "Empty audio file — no samples recorded."
        case .microphoneAudioUnusable:
            return "Microphone audio was not usable. Open the Meetings page to retry the saved meeting."
        case .noSpeechDetected:
            return "No speech detected in the audio."
        case .recordingTooShort(let duration):
            return "Recording too short (\(String(format: "%.1f", duration))s). At least 2 seconds required."
        case .invalidAudioFormat(let detail):
            return "Invalid audio format: \(detail)"
        case .missingSystemAudio:
            return "System audio is required. Please grant System Audio Recording permission in System Settings."
        case .modelNotLoaded(let model):
            return "\(model) model not loaded"
        case .modelInferenceFailed(let model, let underlying):
            return "\(model) inference failed: \(underlying)"
        case .saveFailed(let detail):
            return "Failed to save transcript: \(detail)"
        case .unknown(let underlying):
            return underlying
        }
    }

    /// Whether this error could succeed on retry.
    /// Audio data errors are permanent. Model/storage errors may be transient.
    public var isRetryable: Bool {
        switch self {
        case .emptyAudioFile, .microphoneAudioUnusable, .noSpeechDetected, .recordingTooShort, .invalidAudioFormat, .missingSystemAudio:
            return false
        case .modelNotLoaded, .modelInferenceFailed, .saveFailed, .unknown:
            return true
        }
    }
}

/// Speaker confidence level from voice fingerprint matching
public enum SpeakerConfidence: String, Codable, Sendable {
    case high
    case medium
}

// MARK: - Speaker Naming Flow Types

/// Which audio channel a diarized speaker came from.
/// Remote participants come in on `.system` (Zoom/Teams/etc. output captured via process tap).
/// People physically in the room come in on `.mic` when local diarization is enabled.
public enum UtteranceChannel: String, Sendable, Hashable {
    case mic
    case system

    /// Canonical key for speaker maps keyed by channel + diarizer ID (e.g. "system_0", "mic_2").
    /// Public so app-side review surfaces can join updates back to entries with the same key.
    public func speakerKey(diarizerSpeakerId: String) -> String {
        "\(rawValue)_\(diarizerSpeakerId)"
    }
}

/// A named person the user can link a detected speaker to.
public struct SpeakerIdentityOption: Identifiable, Hashable {
    public let id: UUID
    public let displayName: String
    public let callCount: Int
    /// Distinct meetings this person was confirmed in, and whether their
    /// lifeline is healthy, so a review that names a voice as this person can
    /// show their voice print's progress.
    public let confirmedMeetings: Int
    public let isTrusted: Bool
    public let earnsConfirmation: Bool
    /// The bar this review's meeting used for this person. Nil for callers
    /// without meeting context, which retain the standard confirmation bar.
    public let requiredMeetings: Int?

    public init(id: UUID, displayName: String, callCount: Int, confirmedMeetings: Int = 0, isTrusted: Bool = true, earnsConfirmation: Bool = true, requiredMeetings: Int? = nil) {
        self.id = id
        self.displayName = displayName
        self.callCount = callCount
        self.confirmedMeetings = confirmedMeetings
        self.isTrusted = isTrusted
        self.earnsConfirmation = earnsConfirmation
        self.requiredMeetings = requiredMeetings
    }
}

/// Request to show the speaker naming UI after transcription completes
public struct SpeakerNamingRequest {
    /// Unique ownership token for this exact review generation. Replacement
    /// retranscription preserves the transcript UUID, so transcript identity
    /// alone cannot distinguish a stale sheet from the fresh review.
    public let id: UUID
    public let speakers: [SpeakerNamingEntry]
    public let knownPeople: [SpeakerIdentityOption]
    /// Names this meeting's voices were given automatically (confident
    /// returning speakers), so a review can show them as already known
    /// next to the voices it asks about. Display only; never re-saved.
    public let recognizedSpeakerNames: [String]
    /// The remote voices behind those names, with a clip each, so a review
    /// can offer "Not Taylor?" and save a correction. They are never asked
    /// about: a request can have only these (everyone was recognized), and
    /// the review window skips such a request while the notch island lists
    /// who was on the call.
    public let recognizedSpeakers: [SpeakerNamingEntry]
    public let transcriptURL: URL
    public let systemAudioURL: URL?
    public let micAudioURL: URL?
    public let shouldRemoveTemporaryAudioOnCleanup: Bool
    public let shouldRemoveMicAudioOnCleanup: Bool
    public let shouldRemoveSystemAudioOnCleanup: Bool
    public let sourceFailedTranscriptionId: UUID?
    public let importedRecoverySession: (any ImportedTranscriptionRecoverySession)?
    public let onComplete: ([SpeakerNameUpdate]) -> Void

    public init(
        id: UUID = UUID(),
        speakers: [SpeakerNamingEntry],
        knownPeople: [SpeakerIdentityOption] = [],
        recognizedSpeakerNames: [String] = [],
        recognizedSpeakers: [SpeakerNamingEntry] = [],
        transcriptURL: URL,
        transcriptId: UUID,
        systemAudioURL: URL?,
        micAudioURL: URL?,
        shouldRemoveTemporaryAudioOnCleanup: Bool = true,
        shouldRemoveMicAudioOnCleanup: Bool? = nil,
        shouldRemoveSystemAudioOnCleanup: Bool? = nil,
        sourceFailedTranscriptionId: UUID? = nil,
        importedRecoverySession: (any ImportedTranscriptionRecoverySession)? = nil,
        onComplete: @escaping ([SpeakerNameUpdate]) -> Void
    ) {
        self.id = id
        self.speakers = speakers
        self.knownPeople = knownPeople
        self.recognizedSpeakerNames = recognizedSpeakerNames
        self.recognizedSpeakers = recognizedSpeakers
        self.transcriptURL = transcriptURL
        self.transcriptId = transcriptId
        self.systemAudioURL = systemAudioURL
        self.micAudioURL = micAudioURL
        let removeMic = shouldRemoveMicAudioOnCleanup ?? shouldRemoveTemporaryAudioOnCleanup
        let removeSystem = shouldRemoveSystemAudioOnCleanup ?? (systemAudioURL != nil && shouldRemoveTemporaryAudioOnCleanup)
        self.shouldRemoveTemporaryAudioOnCleanup = removeMic && (systemAudioURL == nil || removeSystem)
        self.shouldRemoveMicAudioOnCleanup = removeMic
        self.shouldRemoveSystemAudioOnCleanup = removeSystem
        self.sourceFailedTranscriptionId = sourceFailedTranscriptionId
        self.importedRecoverySession = importedRecoverySession
        self.onComplete = onComplete
    }

    public let transcriptId: UUID

    /// Every voice named silently in this meeting, one per voice (not deduped
    /// by name like `recognizedSpeakerNames`), with its profile. Review
    /// analytics use it to group voices by person; never shown or saved.
    public var recognizedVoices: [SpeakerNamingRecognizedVoice] = []

    /// True when the review has voices to ask about. A request that only
    /// lists recognized voices has nothing that needs an answer.
    public var asksAboutVoices: Bool { !speakers.isEmpty }
}

/// One voice the pipeline named silently, for review analytics.
public struct SpeakerNamingRecognizedVoice: Sendable, Equatable {
    public let diarizerSpeakerId: String
    public let channel: UtteranceChannel
    public let profileId: UUID

    public init(diarizerSpeakerId: String, channel: UtteranceChannel, profileId: UUID) {
        self.diarizerSpeakerId = diarizerSpeakerId
        self.channel = channel
        self.profileId = profileId
    }
}

/// A single speaker needing naming or confirmation
public struct SpeakerNamingEntry: Identifiable, Sendable {
    public let id: UUID                     // persistent speaker ID from SpeakerDatabase
    public let suggestedProfileId: UUID?    // existing person this row suggests, if any
    public let diarizerSpeakerId: String    // "0", "1" — diarizer ID used for transcript string matching
    public let channel: UtteranceChannel    // .mic (local) vs .system (remote)
    public let clipURL: URL                 // temporary WAV clip for playback
    public let sampleText: String           // representative quote from transcript
    public let currentName: String?         // nil if unknown speaker
    public let matchSimilarity: Double?     // cosine similarity score
    public let matchSecondSimilarity: Double? // runner-up similarity, for margin metrics
    public let callCount: Int               // how many times this profile has been seen
    public let needsNaming: Bool            // true = unknown speaker (show text field)
    public let needsConfirmation: Bool      // true = known but low confidence (show confirm/deny)
    public let sessionEmbedding: [Float]?   // mean embedding from the current meeting
    public let matchedProfileSnapshot: SpeakerProfile? // pre-meeting DB profile for correction rollback
    /// For an "Is this …?" row: how many distinct meetings this person was
    /// confirmed in before this one, and how many this meeting needs before
    /// Transcripted names them on its own. Nil when there's nothing to show.
    public var confirmationProgress: SpeakerNamingConfirmationProgress?
    /// The name the call app showed while this voice was talking (Zoom, Meet,
    /// Teams or Slack, read over Accessibility). A hint the review shows next
    /// to the voice: it never fills the name field on its own and is never
    /// saved untouched; nothing is learned until the person picks or types
    /// a name. Local only.
    public var callAppShownName: String?
    /// The named profile the matcher scored highest for this voice before any
    /// gate (`SpeakerMatchingService.bestNamedCandidate`), and that score. Review
    /// analytics only (did the matcher rank the right person first?); nil when
    /// no named profile qualified or the path doesn't carry it.
    public var topNamedProfileId: UUID?
    public var topNamedSimilarity: Double?

    public init(
        id: UUID,
        suggestedProfileId: UUID? = nil,
        diarizerSpeakerId: String,
        channel: UtteranceChannel = .system,
        clipURL: URL,
        sampleText: String,
        currentName: String?,
        matchSimilarity: Double?,
        matchSecondSimilarity: Double? = nil,
        callCount: Int = 0,
        needsNaming: Bool,
        needsConfirmation: Bool,
        sessionEmbedding: [Float]? = nil,
        matchedProfileSnapshot: SpeakerProfile? = nil
    ) {
        self.id = id
        self.suggestedProfileId = suggestedProfileId
        self.diarizerSpeakerId = diarizerSpeakerId
        self.channel = channel
        self.clipURL = clipURL
        self.sampleText = sampleText
        self.currentName = currentName
        self.matchSimilarity = matchSimilarity
        self.matchSecondSimilarity = matchSecondSimilarity
        self.callCount = callCount
        self.needsNaming = needsNaming
        self.needsConfirmation = needsConfirmation
        self.sessionEmbedding = sessionEmbedding
        self.matchedProfileSnapshot = matchedProfileSnapshot
    }
}

/// Progress toward silent naming for one suggested person, as the review shows it.
public struct SpeakerNamingConfirmationProgress: Sendable, Equatable {
    /// Distinct meetings the person was confirmed in before this review.
    public let confirmedMeetings: Int
    /// Confirmed meetings needed before Transcripted names them on its own in a
    /// meeting like this one (`SpeakerNamingPolicy.requiredConfirmedMeetings`,
    /// or the lower lineup bar when their name is on the meeting's lineup).
    public let requiredMeetings: Int

    /// False while the person is on probation after a correction or dispute,
    /// so Transcripted asks again even past the bar.
    public let isTrusted: Bool
    /// False if this profile already has a confirmation for this recording.
    public let earnsConfirmation: Bool

    public init(confirmedMeetings: Int, requiredMeetings: Int, isTrusted: Bool = true, earnsConfirmation: Bool = true) {
        self.confirmedMeetings = confirmedMeetings
        self.requiredMeetings = requiredMeetings
        self.isTrusted = isTrusted
        self.earnsConfirmation = earnsConfirmation
    }

    /// New / Learning / Auto for the review's dial.
    public var tier: SpeakerNamingTier {
        SpeakerNamingTier.tier(confirmedMeetings: confirmedMeetings, requiredMeetings: requiredMeetings, isTrusted: isTrusted)
    }
}

/// Per-speaker context captured during one transcription run for one channel.
/// Keeps enough information around to safely recover from a false-positive match.
public struct ChannelSpeakerContext: Sendable {
    public let persistentSpeakerId: UUID
    public let sessionEmbedding: [Float]?
    public let matchedProfileSnapshot: SpeakerProfile?
    public let matchSimilarity: Double?
    /// Similarity of the next-closest profile that cleared the match floor (the runner-up),
    /// or nil if unknown / no runner-up. Feeds `SpeakerNamingPolicy`'s auto-accept margin guard.
    public let matchSecondSimilarity: Double?
    /// Winner's cosine to its blended *average* representative (exemplars excluded), and the
    /// highest average cosine among the other candidate profiles. Feed
    /// `SpeakerNamingPolicy.shouldAutoAccept`'s `marginSimilarities` so the auto-accept margin is
    /// computed on the average, not the best exemplar (see
    /// docs/speaker-eval-exemplar-delta-2026-07.md). nil on paths that don't carry a match result.
    public let matchAverageSimilarity: Double?
    public let matchSecondBestAverageSimilarity: Double?
    /// Ungated best named candidate for review analytics
    /// (`SpeakerMatchingService.bestNamedCandidate`); never read by a decision.
    public var topNamedProfileId: UUID?
    public var topNamedSimilarity: Double?

    public init(
        persistentSpeakerId: UUID,
        sessionEmbedding: [Float]?,
        matchedProfileSnapshot: SpeakerProfile?,
        matchSimilarity: Double?,
        matchSecondSimilarity: Double? = nil,
        matchAverageSimilarity: Double? = nil,
        matchSecondBestAverageSimilarity: Double? = nil
    ) {
        self.persistentSpeakerId = persistentSpeakerId
        self.sessionEmbedding = sessionEmbedding
        self.matchedProfileSnapshot = matchedProfileSnapshot
        self.matchSimilarity = matchSimilarity
        self.matchSecondSimilarity = matchSecondSimilarity
        self.matchAverageSimilarity = matchAverageSimilarity
        self.matchSecondBestAverageSimilarity = matchSecondBestAverageSimilarity
    }
}

/// Result of user naming/confirming a speaker
public struct SpeakerNameUpdate: Sendable {
    public let persistentSpeakerId: UUID
    public let diarizerSpeakerId: String
    public let channel: UtteranceChannel
    public let newName: String
    public let previousName: String?
    public let action: NamingAction
    public let resolvedPersistentSpeakerId: UUID?
    /// True when this answer is a default the review showed and the person
    /// never changed (the mic line's "You"). It still saves, but it is not
    /// a judgement about anyone's voice, so it never disputes a match.
    public var isUntouchedDefault = false

    public init(
        persistentSpeakerId: UUID,
        diarizerSpeakerId: String,
        channel: UtteranceChannel = .system,
        newName: String,
        previousName: String? = nil,
        action: NamingAction,
        resolvedPersistentSpeakerId: UUID? = nil
    ) {
        self.persistentSpeakerId = persistentSpeakerId
        self.diarizerSpeakerId = diarizerSpeakerId
        self.channel = channel
        self.newName = newName
        self.previousName = previousName
        self.action = action
        self.resolvedPersistentSpeakerId = resolvedPersistentSpeakerId
    }

    public enum NamingAction: Sendable {
        case named      // user typed a name for unknown speaker
        case confirmed  // user confirmed suggested name
        case corrected  // user rejected suggestion and typed correct name
        case merged(targetProfileId: UUID)  // user linked this speaker to an existing profile
        case collapsedToMe  // user clicked "Keep as You" — collapse this mic speaker into the single owner
        case discardedFromDatabase  // user kept this review row out of the speaker database
    }
}
