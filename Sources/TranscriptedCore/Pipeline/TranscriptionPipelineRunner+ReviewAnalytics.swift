import Foundation

extension TranscriptionTaskManager {
    /// Review rows carry the matcher's ungated best named candidate from their
    /// channel's context (`ChannelSpeakerContext.topNamedProfileId`), so the
    /// review's analytics can say whether the person picked was ranked first.
    /// Display and decisions never read it. The candidate was ranked before
    /// the after-meeting duplicate merge, so it is followed to its merge
    /// survivor (`survivor`), the id the person is saved under now.
    nonisolated static func withTopNamedCandidates(
        _ entries: [SpeakerNamingEntry],
        channel: UtteranceChannel,
        contexts: [String: ChannelSpeakerContext],
        survivor: (UUID) -> UUID? = { _ in nil }
    ) -> [SpeakerNamingEntry] {
        entries.map { entry in
            guard entry.channel == channel, let context = contexts[entry.diarizerSpeakerId] else { return entry }
            var entry = entry
            entry.topNamedProfileId = context.topNamedProfileId.map { finalSurvivor(of: $0, survivor: survivor) }
            entry.topNamedSimilarity = context.topNamedSimilarity
            return entry
        }
    }

    /// One row per voice named silently, for the review's analytics. Auto-
    /// accepts are collected before the after-meeting duplicate merge, so each
    /// profile is followed to its merge survivor (`survivor`).
    nonisolated static func recognizedVoices(
        _ autoAccepts: [(speakerId: String, channel: UtteranceChannel, profileId: UUID)],
        survivor: (UUID) -> UUID? = { _ in nil }
    ) -> [SpeakerNamingRecognizedVoice] {
        var seen: Set<String> = []
        return autoAccepts.compactMap { voice in
            guard seen.insert(voice.channel.speakerKey(diarizerSpeakerId: voice.speakerId)).inserted else { return nil }
            return SpeakerNamingRecognizedVoice(
                diarizerSpeakerId: voice.speakerId, channel: voice.channel,
                profileId: finalSurvivor(of: voice.profileId, survivor: survivor)
            )
        }
    }

    /// Follows merge history to the profile that holds `id` now; stops on a cycle.
    nonisolated static func finalSurvivor(of id: UUID, survivor: (UUID) -> UUID?) -> UUID {
        var current = id
        var seen: Set<UUID> = [id]
        while let next = survivor(current), seen.insert(next).inserted { current = next }
        return current
    }
}
