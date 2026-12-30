import Foundation

/// Cuts long mic speech segments where the other people start or stop
/// talking.
///
/// On laptop speakers the mic hears the call too, so it never goes quiet
/// between turns and the silence split hands speech-to-text one long segment
/// (a whole three-minute meeting came back as a single "You" line). That line
/// mixes the local user's words with the call's echo, sits at one timestamp,
/// and leaves `MicSpeakerEchoFilter` nothing to line up with the call. Cutting
/// at the call's turn edges, at the quietest mic moment nearby, gives pieces
/// that are either the call heard back or the local user, each at its own time.
///
/// It only cuts a mic segment when the mic visibly heard the call during it:
/// the mic's loudness has to rise and fall with the call's through the call
/// speech inside the segment, pooled over at least `minimumCheckedStretch`
/// (`minimumEchoCorrelation`). With headphones the two are unrelated, so the
/// mic is left exactly as the silence split made it. Cutting there would only
/// risk words: speech-to-text can return nothing for a piece cut mid-sentence.
/// Measured on call stretches of 4 s or more: 0.70-0.88 with the call on
/// speakers at 75% volume (all cut), mostly above 0.55 at 45% (14 of 17 cut);
/// unrelated audio passes about 1 time in 80, and even then the cut only
/// lands on a quiet moment. Quiet echo that isn't cut still gets trimmed by
/// `MicSpeakerEchoFilter`.
enum MicCallTurnSplitter {
    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
        var recoveredQuietSpeech = false
    }

    /// No piece shorter than this; speech-to-text needs about a second.
    static let minimumPiece: Double = 1.0
    /// How far a cut may move to land on a quiet moment.
    static let snapWindow: Double = 0.4
    /// Call turns closer than this count as one stretch of call speech.
    static let callTurnJoinGap: Double = 0.5
    /// Less call speech than this inside a mic segment doesn't give the
    /// loudness check enough to go on.
    static let minimumCheckedStretch: Double = 4.0
    static let minimumEchoCorrelation = 0.55
    /// A call frame counts as talking within 20 dB of the loudest one nearby.
    static let callSpeechRange: Float = 0.1
    /// Up to 0.3 s for the call to come out of the speakers and reach the mic.
    static let maximumEchoLagFrames = 3

    /// Call turns joined into stretches of call speech.
    static func callStretches(_ callTurns: [Span], joinGap: Double = callTurnJoinGap) -> [Span] {
        let sorted = callTurns
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        guard var current = sorted.first else { return [] }
        var stretches: [Span] = []
        for turn in sorted.dropFirst() {
            if turn.start - current.end < joinGap {
                current = Span(start: current.start, end: max(current.end, turn.end))
            } else {
                stretches.append(current)
                current = turn
            }
        }
        stretches.append(current)
        return stretches
    }

    /// Whether the mic's loudness follows the call's through `stretches`
    /// (pooled), from per-frame RMS of both tracks (`frameDuration` apart).
    /// Pearson correlation of log loudness, best over a short echo lag.
    static func micHeardCall(
        during stretches: [Span],
        micFrames: [Float],
        callFrames: [Float],
        frameDuration: Double
    ) -> Bool {
        let total = stretches.reduce(0) { $0 + max(0, $1.end - $1.start) }
        guard total >= minimumCheckedStretch else { return false }
        return correlation(during: stretches, micFrames: micFrames, callFrames: callFrames, frameDuration: frameDuration)
            >= minimumEchoCorrelation
    }

    /// Pearson correlation of log loudness, pooled over `stretches`, best
    /// over a short echo lag (the mic hears each call frame up to
    /// `maximumEchoLagFrames` later). Only frames where the call is talking
    /// count (within `callSpeechRange` of its loudest frame there): silence
    /// on both tracks agrees perfectly and would make two unrelated voices
    /// look like echo. -1 when there's too little to compare.
    static func correlation(
        during stretches: [Span],
        micFrames: [Float],
        callFrames: [Float],
        frameDuration: Double,
        minimumFrames: Int = minimumTalkingFrames
    ) -> Double {
        let frameCount = min(callFrames.count, micFrames.count)
        var loudest: Float = 0
        let stretches = stretches.filter { $0.start.isFinite && $0.end.isFinite && frameDuration > 0 }
        let lastTime = Double(frameCount) * frameDuration
        for stretch in stretches {
            let first = max(0, Int(max(0, stretch.start) / frameDuration))
            let last = min(frameCount, Int(min(lastTime, stretch.end) / frameDuration))
            if last > first { loudest = max(loudest, callFrames[first..<last].max() ?? 0) }
        }
        let talking = max(loudest * callSpeechRange, 1e-3)
        var best = -1.0
        for lag in 0...maximumEchoLagFrames {
            var call: [Double] = []
            var mic: [Double] = []
            for stretch in stretches {
                let first = max(0, Int(max(0, stretch.start) / frameDuration))
                let last = min(frameCount, Int(min(lastTime, stretch.end) / frameDuration))
                guard last - lag > first else { continue }
                for frame in first..<(last - lag) where callFrames[frame] >= talking {
                    call.append(log(Double(callFrames[frame]) + 1e-5))
                    mic.append(log(Double(micFrames[frame + lag]) + 1e-5))
                }
            }
            guard call.count >= minimumFrames else { continue }
            best = max(best, pearson(mic, call))
        }
        return best
    }

    /// Two seconds of the call talking, at least, before its loudness is
    /// compared with the mic's: fewer frames agree by chance too often.
    static let minimumTalkingFrames = 20

    /// Whether the mic's loudness leads the call's through `span`: the call
    /// played the local user's own voice back, so the mic is the original and
    /// must stay. Speaker echo reaches the mic within a frame of the call;
    /// a voice sent out and played back takes 0.2-1.5 s.
    static func micLeadsCall(
        during span: ClosedRange<Double>,
        micFrames: [Float],
        callFrames: [Float],
        frameDuration: Double
    ) -> Bool {
        guard span.lowerBound.isFinite, span.upperBound.isFinite, frameDuration > 0 else { return false }
        // A few words take under a second; look at the surrounding
        // `minimumDirectionWindow` so a short phrase still gets a verdict.
        let middle = (span.lowerBound + span.upperBound) / 2
        let half = max(span.upperBound - span.lowerBound, minimumDirectionWindow) / 2
        let frameLimit = max(callFrames.count, micFrames.count)
        let first = max(0, Int(max(0, middle - half) / frameDuration))
        let last = min(frameLimit, Int(min(Double(frameLimit) * frameDuration, middle + half) / frameDuration) + 1)
        guard last - first >= 10 else { return false }
        // The follower's copy runs `lag` frames past the span, so compare
        // the whole span of the leader with the follower shifted later, each
        // bounded by its own track's length.
        func best(_ lags: ClosedRange<Int>, leader: [Float], follower: [Float]) -> Double {
            var best = -1.0
            for lag in lags {
                let end = min(last, leader.count, follower.count - lag)
                guard end - first >= 10 else { continue }
                let lead = leader[first..<end].map { log(Double($0) + 1e-5) }
                let follow = follower[(first + lag)..<(end + lag)].map { log(Double($0) + 1e-5) }
                best = max(best, pearson(follow, lead))
            }
            return best
        }
        let micLeads = best(returnedVoiceLagFrames, leader: micFrames, follower: callFrames)
        let callLeads = best(0...maximumEchoLagFrames, leader: callFrames, follower: micFrames)
        return micLeads >= minimumEchoCorrelation && micLeads > callLeads + 0.1
    }

    /// The shortest stretch the direction check looks at.
    static let minimumDirectionWindow: Double = 2.0
    /// 0.2-1.5 s: how late a call plays back a voice it sent.
    static let returnedVoiceLagFrames = 2...15

    /// Whether the mic's loudness followed the call's around the words in
    /// `span`: the echo filter's acoustic proof that the call reached the mic
    /// there. Text alone can't tell speaker echo from two people saying the
    /// same words. The window is centered on the words, at least
    /// `minimumCheckedStretch` long, and kept inside their stretch of call
    /// speech when that is long enough, so a switch to headphones mid-call
    /// isn't vouched for by echo from earlier. A short stretch is judged
    /// whole. The bar is lower than the splitter's because the words must
    /// match too.
    static func micFollowedCall(
        around span: ClosedRange<Double>,
        callStretches stretches: [Span],
        micFrames: [Float],
        callFrames: [Float],
        frameDuration: Double
    ) -> Bool {
        guard span.lowerBound.isFinite, span.upperBound.isFinite else { return false }
        let middle = (span.lowerBound + span.upperBound) / 2
        let length = max(span.upperBound - span.lowerBound, minimumCheckedStretch)
        var window = Span(start: middle - length / 2, end: middle + length / 2)
        if let stretch = stretches.first(where: { $0.start <= middle && middle <= $0.end }) {
            if stretch.end - stretch.start <= length {
                let center = (stretch.start + stretch.end) / 2
                window = Span(start: center - length / 2, end: center + length / 2)
            } else if window.start < stretch.start {
                window = Span(start: stretch.start, end: stretch.start + length)
            } else if window.end > stretch.end {
                window = Span(start: stretch.end - length, end: stretch.end)
            }
        }
        window = Span(start: max(0, window.start), end: window.end)
        guard correlation(during: [window], micFrames: micFrames, callFrames: callFrames, frameDuration: frameDuration)
            >= minimumEchoFilterCorrelation else { return false }
        // The words themselves must follow the call too, when they cover
        // enough call speech to tell: echo from earlier in the window can't
        // vouch for words said after a switch to headphones.
        let words = Span(start: max(0, span.lowerBound - echoLagSlack), end: span.upperBound + echoLagSlack)
        let own = correlation(
            during: [words], micFrames: micFrames, callFrames: callFrames,
            frameDuration: frameDuration, minimumFrames: minimumOwnTalkingFrames
        )
        return own < -0.99 || own >= minimumEchoFilterCorrelation
    }

    /// The words' own check needs this many frames of the call talking.
    static let minimumOwnTalkingFrames = 10
    /// Room around the words for the echo's delay.
    static let echoLagSlack: Double = 0.3

    static let minimumEchoFilterCorrelation = 0.45
    /// The echo proof joins call turns across the same pauses the saved
    /// transcript does, so a short diarizer piece is judged with its turn.
    static let echoProofJoinGap: Double = 1.5

    static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        guard x.count == y.count, x.count > 1 else { return 0 }
        let n = Double(x.count)
        let meanX = x.reduce(0, +) / n
        let meanY = y.reduce(0, +) / n
        var covariance = 0.0, varianceX = 0.0, varianceY = 0.0
        for i in x.indices {
            let dx = x[i] - meanX, dy = y[i] - meanY
            covariance += dx * dy
            varianceX += dx * dx
            varianceY += dy * dy
        }
        guard varianceX > 1e-12, varianceY > 1e-12 else { return 0 }
        return covariance / (varianceX * varianceY).squareRoot()
    }

    /// `micHeardCall(stretches)` says whether the mic picked up the call
    /// speech inside one mic segment; only then is that segment cut, at every
    /// edge of that call speech. `quietestTime(near, window)` returns the
    /// quietest mic moment within `window` of `near`, or nil when there's no
    /// mic audio there.
    static func split(
        _ segments: [Span],
        callTurns: [Span],
        micHeardCall: ([Span]) -> Bool,
        quietestTime: (_ near: Double, _ window: Double) -> Double?
    ) -> [Span] {
        let stretches = callStretches(callTurns)
        guard !stretches.isEmpty else { return segments }
        // Each stretch's own verdict, worked out once however many mic
        // segments it spans (a two-hour call is one stretch).
        var stretchHeard: [Int: Bool] = [:]
        func heard(_ index: Int) -> Bool {
            if let known = stretchHeard[index] { return known }
            let stretch = stretches[index]
            let center = (stretch.start + stretch.end) / 2
            let half = max(stretch.end - stretch.start, minimumCheckedStretch) / 2
            let verdict = micHeardCall([Span(start: max(0, center - half), end: center + half)])
            stretchHeard[index] = verdict
            return verdict
        }
        var pieces: [Span] = []
        // Both lists are in time order, so walk the call stretches with a
        // cursor instead of scanning them all for every mic segment.
        var cursor = 0
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard segment.start.isFinite, segment.end.isFinite else {
                pieces.append(segment)
                continue
            }
            while cursor < stretches.count, stretches[cursor].end <= segment.start { cursor += 1 }
            var overlapping: [Int] = []
            var index = cursor
            while index < stretches.count, stretches[index].start < segment.end {
                overlapping.append(index)
                index += 1
            }
            // A segment wholly inside one stretch has no edge to cut at.
            let hasEdge = overlapping.contains {
                (stretches[$0].start > segment.start && stretches[$0].start < segment.end)
                    || (stretches[$0].end > segment.start && stretches[$0].end < segment.end)
            }
            guard hasEdge else {
                pieces.append(segment)
                continue
            }
            let inside = overlapping.map { stretches[$0] }.compactMap { stretch -> Span? in
                let start = max(stretch.start, segment.start)
                let end = min(stretch.end, segment.end)
                return end > start ? Span(start: start, end: end) : nil
            }
            // Each cut needs its own call stretch to show echo, so echo early
            // in a long segment can't authorize a cut during later local
            // speech. A short stretch is judged with the call speech around it.
            let edges = overlapping
                .filter(heard)
                .flatMap { [stretches[$0].start, stretches[$0].end] }
                .filter { $0 > segment.start && $0 < segment.end }
            guard !edges.isEmpty, micHeardCall(inside) else {
                pieces.append(segment)
                continue
            }
            var cuts: [Double] = []
            var pieceStart = segment.start
            for edge in edges {
                guard let quiet = quietestTime(edge, snapWindow) else { continue }
                let cut = min(max(quiet, edge - snapWindow), edge + snapWindow)
                guard cut - pieceStart >= minimumPiece, segment.end - cut >= minimumPiece else { continue }
                cuts.append(cut)
                pieceStart = cut
            }
            var start = segment.start
            for cut in cuts {
                pieces.append(Span(start: start, end: cut, recoveredQuietSpeech: segment.recoveredQuietSpeech))
                start = cut
            }
            pieces.append(Span(start: start, end: segment.end, recoveredQuietSpeech: segment.recoveredQuietSpeech))
        }
        return pieces
    }
}
