import XCTest
@testable import TranscriptedCore

/// Promise: finding single-speaker evidence with one time-ordered sweep
/// names, withholds and scores every voice exactly as testing every person
/// at every elementary interval did, including overlapping tiles, touching
/// edges, coverage clipping, self names and adjacent-double boundaries.
final class CallSpeakerAttributionSweepParityTests: XCTestCase {
    private typealias Policy = CallSpeakerAttributionPolicy
    private typealias Span = (start: Double, end: Double)

    // MARK: - The quadratic algorithm, kept as the reference

    private func merged(_ spans: [Span]) -> [Span] {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var result: [Span] = []
        for span in sorted {
            if let last = result.last, span.start <= last.end {
                result[result.count - 1].end = max(last.end, span.end)
            } else {
                result.append(span)
            }
        }
        return result
    }

    private func referenceEvidence(_ activity: CallSpeakerActivity, selfKeys: Set<String>) -> [(key: String, start: Double, end: Double)] {
        let coverage = merged(activity.coverage.map { ($0.start, $0.end) })
        var raw: [String: [Span]] = [:]
        for interval in activity.intervals {
            let key = Policy.normalizedKey(interval.name)
            guard !key.isEmpty, !selfKeys.contains(key), interval.end > interval.start else { continue }
            if coverage.isEmpty {
                raw[key, default: []].append((interval.start, interval.end))
            } else {
                for span in coverage {
                    let start = max(span.start, interval.start)
                    let end = min(span.end, interval.end)
                    if end > start { raw[key, default: []].append((start, end)) }
                }
            }
        }
        let byKey = raw.mapValues { merged($0) }
        let boundaries = Array(Set(byKey.values.flatMap { $0.flatMap { [$0.start, $0.end] } })).sorted()
        guard boundaries.count >= 2 else { return [] }
        var pieces: [(key: String, start: Double, end: Double)] = []
        for index in 0..<(boundaries.count - 1) {
            let start = boundaries[index], end = boundaries[index + 1]
            let middle = (start + end) / 2
            let active = byKey.filter { $0.value.contains { $0.start <= middle && middle < $0.end } }
            if active.count == 1 { pieces.append((active.first!.key, start, end)) }
        }
        return pieces
    }

    private func referenceAttribute(activity: CallSpeakerActivity, clusters: [String: [Policy.SpeechSpan]]) -> Policy.Outcome {
        guard !clusters.isEmpty else { return Policy.Outcome() }
        let thresholds = Policy.Thresholds.default
        let selfKeys = Set(activity.selfNames.map(Policy.normalizedKey))
        var counts: [String: [String: Int]] = [:]
        for raw in activity.intervals.map(\.name) + activity.rosterNames {
            let key = Policy.normalizedKey(raw)
            guard !key.isEmpty, !selfKeys.contains(key) else { continue }
            counts[key, default: [:]][raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "), default: 0] += 1
        }
        let spellings = counts.mapValues { $0.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }!.key }
        guard activity.sawSpeakingIndicator else { return Policy.Outcome(withheld: clusters.mapValues { _ in .noEvidence }) }

        let evidence = referenceEvidence(activity, selfKeys: selfKeys)
        var outcome = Policy.Outcome()
        for (clusterId, spans) in clusters {
            let speech = merged(spans.map { ($0.start, $0.end) })
            let totalSpeech = speech.reduce(0) { $0 + ($1.end - $1.start) }
            var overlapByKey: [String: Double] = [:]
            for piece in evidence {
                let overlap = speech.reduce(0) { $0 + max(0, min($1.end, piece.end) - max($1.start, piece.start)) }
                if overlap > 0 { overlapByKey[piece.key, default: 0] += overlap }
            }
            let evidenceTotal = overlapByKey.values.reduce(0, +)
            guard evidenceTotal > 0 else { outcome.withheld[clusterId] = .noEvidence; continue }
            let best = overlapByKey.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }!
            if best.value < thresholds.minEvidenceSeconds {
                outcome.withheld[clusterId] = .tooLittleEvidence
            } else if best.value / evidenceTotal < thresholds.minShare {
                outcome.withheld[clusterId] = .namesDisagree
            } else if evidenceTotal < thresholds.minCoveredFraction * totalSpeech {
                outcome.withheld[clusterId] = .lowCoverage
            } else {
                outcome.names[clusterId] = spellings[best.key] ?? best.key
                outcome.evidence[clusterId] = Policy.Evidence(
                    seconds: best.value,
                    share: best.value / evidenceTotal,
                    coverage: totalSpeech > 0 ? min(1, evidenceTotal / totalSpeech) : 0)
            }
        }
        return outcome
    }

    // MARK: - Comparison

    private func assertSameOutcome(_ activity: CallSpeakerActivity, _ clusters: [String: [Policy.SpeechSpan]], file: StaticString = #filePath, line: UInt = #line) {
        let actual = Policy.attribute(activity: activity, clusters: clusters)
        let expected = referenceAttribute(activity: activity, clusters: clusters)
        XCTAssertEqual(actual.names, expected.names, file: file, line: line)
        XCTAssertEqual(actual.withheld, expected.withheld, file: file, line: line)
        XCTAssertEqual(Set(actual.evidence.keys), Set(expected.evidence.keys), file: file, line: line)
        for (key, evidence) in expected.evidence {
            // One name's seconds sum in piece order, so every bit matches.
            // The all-names total sums in dictionary order, which Swift does
            // not keep stable between two dictionaries, so allow an ulp there.
            XCTAssertEqual(actual.evidence[key]?.seconds.bitPattern, evidence.seconds.bitPattern, file: file, line: line)
            XCTAssertEqual(actual.evidence[key]?.share ?? -1, evidence.share, accuracy: 1e-12, file: file, line: line)
            XCTAssertEqual(actual.evidence[key]?.coverage ?? -1, evidence.coverage, accuracy: 1e-12, file: file, line: line)
        }
    }

    private let names = ["Alex Kim", "alex  kim", "Blair Ng", "Casey Diaz", "Drew Park", "You", "  "]

    func testRandomCallsMatchTheQuadraticAlgorithm() {
        var generator = ParityRandom(seed: 0xA77_12)
        func time(_ grid: Bool) -> Double {
            // Grid times make touching and shared edges common.
            grid ? Double(generator.next() % 120) / 2 : Double(generator.next() % 600_000) / 10_000
        }
        for round in 0..<600 {
            let grid = round % 2 == 0
            let intervals = (0..<Int(generator.next() % 40)).map { _ -> CallSpeakerActivity.Interval in
                let start = time(grid)
                let length = generator.next() % 7 == 0 ? -1 : Double(generator.next() % 30) / (grid ? 2 : 3)
                return .init(name: names[Int(generator.next() % UInt64(names.count))], start: start, end: start + length)
            }
            let coverage = generator.next() % 3 == 0
                ? (0..<Int(generator.next() % 4)).map { _ -> CallSpeakerActivity.Span in
                    let start = time(grid)
                    return .init(start: start, end: start + Double(generator.next() % 40))
                }
                : []
            let clusters = Dictionary(uniqueKeysWithValues: (0..<Int(generator.next() % 4 + 1)).map { cluster in
                ("\(cluster)", (0..<Int(generator.next() % 12)).map { _ -> Policy.SpeechSpan in
                    let start = time(grid)
                    return .init(start: start, end: start + Double(generator.next() % 20) / 2)
                })
            })
            let activity = CallSpeakerActivity(
                intervals: intervals,
                coverage: coverage,
                rosterNames: generator.next() % 2 == 0 ? ["Casey Diaz", "Blair  Ng"] : [],
                selfNames: generator.next() % 2 == 0 ? ["you"] : [],
                sawSpeakingIndicator: generator.next() % 10 != 0)
            assertSameOutcome(activity, clusters)
        }
    }

    func testAdjacentDoubleBoundariesReadTheMidpointLikeBefore() {
        // Two edges one ulp apart: the midpoint rounds onto one of them.
        let a = 10.0, b = a.nextUp, c = b.nextUp
        let activity = CallSpeakerActivity(
            intervals: [
                .init(name: "Alex Kim", start: 0, end: b),
                .init(name: "Blair Ng", start: a, end: 20),
                .init(name: "Casey Diaz", start: c, end: 30),
            ],
            rosterNames: [], selfNames: [], sawSpeakingIndicator: true)
        assertSameOutcome(activity, ["1": [.init(start: 0, end: 30)], "2": [.init(start: a, end: c)]])
    }

    func testInfiniteAndHugeTimesMatch() {
        let activity = CallSpeakerActivity(
            intervals: [
                .init(name: "Alex Kim", start: -.infinity, end: .infinity),
                .init(name: "Blair Ng", start: 1e308, end: .greatestFiniteMagnitude),
                .init(name: "Casey Diaz", start: .greatestFiniteMagnitude, end: .infinity),
            ],
            rosterNames: [], selfNames: [], sawSpeakingIndicator: true)
        assertSameOutcome(activity, ["1": [.init(start: 0, end: 10)], "2": [.init(start: 1e308, end: .infinity)]])
        let alone = CallSpeakerActivity(
            intervals: [.init(name: "Alex Kim", start: -.infinity, end: .infinity)],
            rosterNames: [], selfNames: [], sawSpeakingIndicator: true)
        assertSameOutcome(alone, ["1": [.init(start: 0, end: 10)]])
    }
}
