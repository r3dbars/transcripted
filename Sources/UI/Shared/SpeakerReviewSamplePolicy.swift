import Foundation

/// One transcript turn for a voice, plus the retained-audio range that
/// belongs to that same turn. Speakers review, Home "Who is this?" quotes,
/// and retained-audio fallback all read this so the words on screen are the
/// words that play. A saved profile clip is a different sample: its quote
/// comes from the sidecar next to the wav, not from this policy.
enum SpeakerReviewSamplePolicy {
    static let maxPreviewDuration: TimeInterval = 8

    struct Window: Equatable, Sendable {
        let startTime: TimeInterval
        let duration: TimeInterval
        let text: String
    }

    struct Sample: Equatable, Sendable {
        let line: HomeMeetingTranscriptLine
        let mixedWindow: Window?
        let channelWindow: Window?
    }

    static func sample(
        matching identity: HomeMeetingSpeakerIdentity,
        in lines: [HomeMeetingTranscriptLine],
        meetingDuration: TimeInterval?
    ) -> Sample? {
        sample(
            persistentSpeakerID: identity.persistentSpeakerID,
            diarizerSpeakerID: identity.diarizerSpeakerID,
            channel: identity.channel,
            in: lines,
            meetingDuration: meetingDuration
        )
    }

    static func sample(
        persistentSpeakerID: UUID?,
        diarizerSpeakerID: String?,
        channel: HomeMeetingSpeakerChannel?,
        in lines: [HomeMeetingTranscriptLine],
        meetingDuration: TimeInterval?,
        preferringMixedAudio: Bool = false
    ) -> Sample? {
        var firstPlayable: Sample?
        var firstQuote: Sample?
        for candidate in rankedSamples(
            persistentSpeakerID: persistentSpeakerID,
            diarizerSpeakerID: diarizerSpeakerID,
            channel: channel,
            in: lines,
            meetingDuration: meetingDuration
        ) {
            if candidate.mixedWindow != nil { return candidate }
            if candidate.channelWindow != nil {
                if !preferringMixedAudio { return candidate }
                firstPlayable = firstPlayable ?? candidate
            }
            firstQuote = firstQuote ?? candidate
        }
        return firstPlayable ?? firstQuote
    }

    /// A turn with overlapping voices can still be isolated on its own channel.
    /// Take the first playable window on each source independently.
    static func playableWindows(
        persistentSpeakerID: UUID?,
        diarizerSpeakerID: String?,
        channel: HomeMeetingSpeakerChannel?,
        in lines: [HomeMeetingTranscriptLine],
        meetingDuration: TimeInterval?
    ) -> (mixed: Window?, channel: Window?) {
        var mixed: Window?
        var isolated: Window?
        for candidate in rankedSamples(
            persistentSpeakerID: persistentSpeakerID,
            diarizerSpeakerID: diarizerSpeakerID,
            channel: channel,
            in: lines,
            meetingDuration: meetingDuration
        ) {
            mixed = mixed ?? candidate.mixedWindow
            isolated = isolated ?? candidate.channelWindow
            if mixed != nil, isolated != nil { break }
        }
        return (mixed, isolated)
    }

    private static func rankedSamples(
        persistentSpeakerID: UUID?,
        diarizerSpeakerID: String?,
        channel: HomeMeetingSpeakerChannel?,
        in lines: [HomeMeetingTranscriptLine],
        meetingDuration: TimeInterval?
    ) -> some Sequence<Sample> {
        rankedLines(
            persistentSpeakerID: persistentSpeakerID,
            diarizerSpeakerID: diarizerSpeakerID,
            channel: channel,
            in: lines
        ).lazy.map { match in
            let line = lines[match.index]
            let mixed = playbackWindow(
                for: line,
                at: match.index,
                in: lines,
                fromMixedAudio: true,
                meetingDuration: meetingDuration
            )
            let channelWindow = playbackWindow(
                for: line,
                at: match.index,
                in: lines,
                fromMixedAudio: false,
                meetingDuration: meetingDuration
            )
            return Sample(
                line: line,
                mixedWindow: mixed,
                channelWindow: channelWindow
            )
        }
    }

    /// The turn whose quote should be shown: the first ranked line that has
    /// a playable mixed-audio window when that file is what Home and Speakers
    /// play, so the words on screen are the words that play. Rank is longest
    /// text, then longest mixed-timeline gap to the next line, then the
    /// earlier start.
    static func representativeLine(
        matching identity: HomeMeetingSpeakerIdentity,
        in lines: [HomeMeetingTranscriptLine]
    ) -> HomeMeetingTranscriptLine? {
        representativeLine(
            persistentSpeakerID: identity.persistentSpeakerID,
            diarizerSpeakerID: identity.diarizerSpeakerID,
            channel: identity.channel,
            in: lines
        )
    }

    static func representativeLine(
        persistentSpeakerID: UUID?,
        diarizerSpeakerID: String?,
        channel: HomeMeetingSpeakerChannel?,
        in lines: [HomeMeetingTranscriptLine]
    ) -> HomeMeetingTranscriptLine? {
        sample(
            persistentSpeakerID: persistentSpeakerID,
            diarizerSpeakerID: diarizerSpeakerID,
            channel: channel,
            in: lines,
            meetingDuration: nil,
            preferringMixedAudio: true
        )?.line
    }

    /// Playback range for an already-chosen line. Start is that line's Home
    /// clock (`startSeconds`). The transcript writer stores whole seconds, so
    /// this is a whole-second offset. Duration is min(8s, next turn on this
    /// source, meeting end). Nil when the next clock is equal or reversed —
    /// the range would not isolate this voice.
    static func playbackWindow(
        for line: HomeMeetingTranscriptLine,
        at index: Int,
        in lines: [HomeMeetingTranscriptLine],
        fromMixedAudio: Bool,
        meetingDuration: TimeInterval?
    ) -> Window? {
        guard let start = line.startSeconds,
              lines.indices.contains(index) else { return nil }
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var end = start + maxPreviewDuration
        if let next = lines.dropFirst(index + 1).first(where: {
            $0.startSeconds != nil && (
                fromMixedAudio
                    || $0.identity.channel == nil
                    || line.identity.channel == nil
                    || $0.identity.channel == line.identity.channel
            )
        }) {
            guard let nextStart = next.startSeconds, nextStart > start else { return nil }
            end = min(end, nextStart)
        }
        if let meetingDuration { end = min(end, meetingDuration) }
        guard end > start else { return nil }
        return Window(startTime: start, duration: end - start, text: text)
    }

    private struct RankedLine {
        let index: Int
        let textLength: Int
        let mixedDuration: TimeInterval
        let start: TimeInterval
    }

    private static func rankedLines(
        persistentSpeakerID: UUID?,
        diarizerSpeakerID: String?,
        channel: HomeMeetingSpeakerChannel?,
        in lines: [HomeMeetingTranscriptLine]
    ) -> [RankedLine] {
        let matches = lines.enumerated().compactMap { index, line -> RankedLine? in
            guard line.identity.persistentSpeakerID == persistentSpeakerID,
                  line.identity.diarizerSpeakerID == diarizerSpeakerID,
                  line.identity.channel == nil || channel == nil || line.identity.channel == channel,
                  let start = line.startSeconds else { return nil }
            let length = line.text.trimmingCharacters(in: .whitespacesAndNewlines).count
            guard length > 0 else { return nil }
            let nextStart = lines.dropFirst(index + 1).lazy.compactMap(\.startSeconds).first ?? start
            return RankedLine(index: index, textLength: length, mixedDuration: max(0, nextStart - start), start: start)
        }
        return matches.sorted { lhs, rhs in
            if lhs.textLength != rhs.textLength { return lhs.textLength > rhs.textLength }
            if lhs.mixedDuration != rhs.mixedDuration { return lhs.mixedDuration > rhs.mixedDuration }
            return lhs.start < rhs.start
        }
    }
}
