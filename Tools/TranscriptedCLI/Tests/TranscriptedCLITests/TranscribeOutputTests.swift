import ArgumentParser
import Foundation
import XCTest
@testable import transcripted_cli

final class TranscribeOutputTests: XCTestCase {
    // MARK: - Format Resolution & Timestamps

    func testFormatResolutionAndMutualExclusion() throws {
        XCTAssertEqual(try TranscribeOutputFormat.resolve(json: false, srt: false), .text)
        XCTAssertEqual(try TranscribeOutputFormat.resolve(json: true, srt: false), .json)
        XCTAssertEqual(try TranscribeOutputFormat.resolve(json: false, srt: true), .srt)
        XCTAssertThrowsError(try TranscribeOutputFormat.resolve(json: true, srt: true)) { error in
            XCTAssertTrue(error is ValidationError)
        }
    }

    func testSRTTimestampFormattingAndNegativeClamp() {
        XCTAssertEqual(TranscribeOutputBuilder.srtTimestamp(0), "00:00:00,000")
        XCTAssertEqual(TranscribeOutputBuilder.srtTimestamp(3661.5), "01:01:01,500")
        XCTAssertEqual(TranscribeOutputBuilder.srtTimestamp(59.999), "00:00:59,999")
        XCTAssertEqual(TranscribeOutputBuilder.srtTimestamp(600.021), "00:10:00,021")
        XCTAssertEqual(TranscribeOutputBuilder.srtTimestamp(-3), "00:00:00,000")
    }

    // MARK: - Segment Grouping & SRT Rendering

    private func token(_ text: String, _ start: Double, _ end: Double) -> TranscribeToken {
        TranscribeToken(text: text, startSeconds: start, endSeconds: end)
    }

    func testSegmentGroupingJoinsSplitsAndSkipsWhitespace() {
        XCTAssertEqual(TranscribeOutputBuilder.segments(from: []), [])
        XCTAssertEqual(
            TranscribeOutputBuilder.segments(from: [token(" ", 0.0, 0.1), token(" ", 5.0, 5.1)]),
            []
        )

        let joined = TranscribeOutputBuilder.segments(from: [
            token(" hello", 0.0, 0.4),
            token(" world", 0.5, 0.9),
        ])
        XCTAssertEqual(joined, [TranscribeSegment(text: "hello world", startSeconds: 0.0, endSeconds: 0.9)])

        let gapSplit = TranscribeOutputBuilder.segments(from: [
            token(" first", 0.0, 0.5),
            token(" part", 0.6, 1.0),
            token(" second", 3.0, 3.5),
            token(" part", 3.6, 4.0),
        ])
        XCTAssertEqual(gapSplit.map(\.text), ["first part", "second part"])
        XCTAssertEqual(gapSplit[0].endSeconds, 1.0)
        XCTAssertEqual(gapSplit[1].startSeconds, 3.0)

        let continuous = (0..<10).map { token(" w\($0)", Double($0), Double($0) + 1.0) }
        let durationSplit = TranscribeOutputBuilder.segments(from: continuous)
        XCTAssertGreaterThan(durationSplit.count, 1)
        for segment in durationSplit {
            XCTAssertLessThanOrEqual(
                segment.endSeconds - segment.startSeconds,
                TranscribeOutputBuilder.defaultMaxSegmentSeconds + 1.0
            )
        }

        let longWord = String(repeating: "a", count: 50)
        XCTAssertEqual(
            TranscribeOutputBuilder.segments(from: [token(" \(longWord)", 0.0, 0.5), token(" \(longWord)", 0.6, 1.1)]).count,
            2
        )

        let sentenceSplit = TranscribeOutputBuilder.segments(from: [
            token(" first", 0.0, 1.2),
            token(" sentence.", 1.3, 2.5),
            token(" second", 2.6, 3.0),
            token(" sentence.", 3.1, 3.5),
        ])
        XCTAssertEqual(sentenceSplit.map(\.text), ["first sentence.", "second sentence."])
    }

    func testSRTRenderingAndMinimumCaptionDuration() {
        let srt = TranscribeOutputBuilder.srt(from: [
            TranscribeSegment(text: "hello world", startSeconds: 0.0, endSeconds: 1.5),
            TranscribeSegment(text: "second line", startSeconds: 2.0, endSeconds: 4.25),
        ])
        XCTAssertEqual(srt, """
        1
        00:00:00,000 --> 00:00:01,500
        hello world

        2
        00:00:02,000 --> 00:00:04,250
        second line

        """)

        let zeroLength = TranscribeOutputBuilder.srt(from: [
            TranscribeSegment(text: "blip", startSeconds: 1.0, endSeconds: 1.0),
        ])
        XCTAssertTrue(zeroLength.contains("00:00:01,000 --> 00:00:01,100"), zeroLength)

        let tightNext = TranscribeOutputBuilder.srt(from: [
            TranscribeSegment(text: "blip", startSeconds: 1.0, endSeconds: 1.0),
            TranscribeSegment(text: "next", startSeconds: 1.05, endSeconds: 2.0),
        ])
        XCTAssertTrue(tightNext.contains("00:00:01,000 --> 00:00:01,050"), tightNext)
    }

    // MARK: - Output Paths & Collision Disambiguation

    func testOutputURLsSwapExtensionsAndDisambiguateBatchCollisions() {
        let out = URL(fileURLWithPath: "/tmp/out", isDirectory: true)
        let input = URL(fileURLWithPath: "/downloads/interview.v2.final.mov")
        XCTAssertEqual(TranscribeOutputBuilder.outputURL(for: input, outputDirectory: out, format: .text).path, "/tmp/out/interview.v2.final.txt")
        XCTAssertEqual(TranscribeOutputBuilder.outputURL(for: input, outputDirectory: out, format: .json).path, "/tmp/out/interview.v2.final.json")
        XCTAssertEqual(TranscribeOutputBuilder.outputURL(for: input, outputDirectory: out, format: .srt).path, "/tmp/out/interview.v2.final.srt")

        let collidingStems = TranscribeOutputBuilder.outputURLs(
            for: ["/a/talk.mp4", "/b/talk.mov", "/c/unique.m4a"].map { URL(fileURLWithPath: $0) },
            outputDirectory: out,
            format: .text
        )
        XCTAssertEqual(collidingStems.map(\.path), ["/tmp/out/talk.mp4.txt", "/tmp/out/talk.mov.txt", "/tmp/out/unique.txt"])

        for format in [TranscribeOutputFormat.text, .json, .srt] {
            let duplicate = TranscribeOutputBuilder.outputURLs(
                for: [URL(fileURLWithPath: "/a/talk.wav"), URL(fileURLWithPath: "/b/talk.wav")],
                outputDirectory: out,
                format: format
            )
            XCTAssertEqual(duplicate.map(\.lastPathComponent), ["talk.wav.\(format.fileExtension)", "talk.wav-2.\(format.fileExtension)"])
        }

        let reservedName = TranscribeOutputBuilder.outputURLs(
            for: ["/a/talk.wav", "/b/talk.wav", "/c/talk.wav-2.aac", "/d/talk.wav"].map { URL(fileURLWithPath: $0) },
            outputDirectory: out,
            format: .text
        )
        XCTAssertEqual(reservedName.map(\.lastPathComponent), ["talk.wav.txt", "talk.wav-3.txt", "talk.wav-2.txt", "talk.wav-4.txt"])

        let caseVariants = TranscribeOutputBuilder.outputURLs(
            for: ["/a/Talk.wav", "/b/talk.wav"].map { URL(fileURLWithPath: $0) },
            outputDirectory: out,
            format: .text
        )
        XCTAssertEqual(caseVariants.map(\.lastPathComponent), ["Talk.txt", "talk-2.txt"])

        let secondaryStem = TranscribeOutputBuilder.outputURLs(
            for: ["/a/talk.mp4", "/b/talk.mov", "/c/talk.mp4.aac"].map { URL(fileURLWithPath: $0) },
            outputDirectory: out,
            format: .text
        )
        XCTAssertEqual(secondaryStem.map(\.lastPathComponent), ["talk.mp4.txt", "talk.mov.txt", "talk.mp4-2.txt"])
    }

    // MARK: - JSON Output & Multi-File Array Contract

    func testEncodeJSONSingleObjectAndMultipleArray() throws {
        let one = TranscribeFileOutput(
            file: "/a.wav", text: "hi", durationSeconds: 1, processingSeconds: 0.5,
            speedFactor: 2, confidence: 0.9,
            segments: [TranscribeSegment(text: "hi", startSeconds: 0, endSeconds: 1)]
        )
        let two = TranscribeFileOutput(
            file: "/b.wav", text: "b", durationSeconds: 2, processingSeconds: 1,
            speedFactor: 2, confidence: 1, segments: []
        )

        let singleObj = try JSONSerialization.jsonObject(with: try TranscribeOutputBuilder.encodeJSON([one])) as? [String: Any]
        XCTAssertEqual(singleObj?["text"] as? String, "hi")
        XCTAssertEqual((singleObj?["segments"] as? [[String: Any]])?.count, 1)

        let multiArray = try JSONSerialization.jsonObject(with: try TranscribeOutputBuilder.encodeJSON([one, two])) as? [[String: Any]]
        XCTAssertEqual(multiArray?.count, 2)
    }

    // A script reading `transcribe a b --json` iterates an array. The shape
    // must not flip to a bare object when only one of several inputs finishes.
    func testStdoutJSONForSeveralInputsIsAlwaysAnArray() throws {
        let finished = TranscribeFileOutput(
            file: "/a.wav", text: "a", durationSeconds: 1, processingSeconds: 1,
            speedFactor: 1, confidence: 1, segments: []
        )
        let oneOfTwo = try XCTUnwrap(TranscribeOutputBuilder.stdoutJSON([finished], inputCount: 2))
        let oneOfTwoArray = try JSONSerialization.jsonObject(with: oneOfTwo) as? [[String: Any]]
        XCTAssertEqual(oneOfTwoArray?.map { $0["file"] as? String }, ["/a.wav"])

        let noneOfTwo = try XCTUnwrap(TranscribeOutputBuilder.stdoutJSON([], inputCount: 2))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: noneOfTwo) as? [Any])?.count, 0)
    }

    func testStdoutJSONForOneInputStaysAnObjectAndNilWhenFailed() throws {
        let finished = TranscribeFileOutput(
            file: "/a.wav", text: "a", durationSeconds: 1, processingSeconds: 1,
            speedFactor: 1, confidence: 1, segments: []
        )
        let data = try XCTUnwrap(TranscribeOutputBuilder.stdoutJSON([finished], inputCount: 1))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["file"] as? String, "/a.wav")
        XCTAssertNil(try TranscribeOutputBuilder.stdoutJSON([], inputCount: 1))
    }
}
