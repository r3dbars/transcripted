import XCTest
@testable import TranscriptedCore

final class TranscriptFrontmatterTests: XCTestCase {
    func testParsesFlatValuesAndBody() throws {
        let raw = """
        ---
        capture_type: meeting
        title: "Product Review: Follow-up"
        duration: "1:02:03"
        total_word_count: 42
        speakers:
          - id: "system_0"
            name: "Alex"
        ---

        ## Transcript

        Hello.
        """

        let document = try XCTUnwrap(TranscriptFrontmatter.document(in: raw))

        XCTAssertEqual(document.values["capture_type"], "meeting")
        XCTAssertEqual(document.values["title"], "Product Review: Follow-up")
        XCTAssertEqual(document.values["duration"], "1:02:03")
        XCTAssertEqual(document.values["total_word_count"], "42")
        XCTAssertNil(document.values["name"])
        XCTAssertEqual(document.body.trimmingCharacters(in: .whitespacesAndNewlines), "## Transcript\n\nHello.")
        XCTAssertTrue(document.lines.contains("speakers:"))
    }

    func testParsesDurationShapes() {
        XCTAssertEqual(TranscriptFrontmatter.durationSeconds(from: "45"), 45)
        XCTAssertEqual(TranscriptFrontmatter.durationSeconds(from: "12:34"), 754)
        XCTAssertEqual(TranscriptFrontmatter.durationSeconds(from: "1:02:03"), 3723)
        XCTAssertNil(TranscriptFrontmatter.durationSeconds(from: "not a duration"))
        XCTAssertNil(TranscriptFrontmatter.durationSeconds(from: "1:bad"))
        XCTAssertNil(TranscriptFrontmatter.durationSeconds(from: "1:02:bad"))
        XCTAssertNil(TranscriptFrontmatter.durationSeconds(from: "1:"))
        XCTAssertNil(TranscriptFrontmatter.durationSeconds(from: "-1:02"))
    }

    func testParsesRecordedAt() throws {
        let date = try XCTUnwrap(
            TranscriptFrontmatter.recordedAt(
                values: [
                    "date": "2026-04-22",
                    "time": "13:14:15"
                ]
            )
        )

        let components = Calendar(identifier: .gregorian)
            .dateComponents(in: TimeZone.current, from: date)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 4)
        XCTAssertEqual(components.day, 22)
        XCTAssertEqual(components.hour, 13)
        XCTAssertEqual(components.minute, 14)
        XCTAssertEqual(components.second, 15)
    }

    /// Regression guard for the DateFormattingHelper.parseDayStamp consolidation
    /// (audit 2026-07-08, W1-A5): `date(values:)` must keep parsing the bare
    /// `yyyy-MM-dd` frontmatter `date` field identically to before.
    func testParsesDateOnly() throws {
        let date = try XCTUnwrap(TranscriptFrontmatter.date(values: ["date": "2026-04-22"]))

        let components = Calendar(identifier: .gregorian)
            .dateComponents(in: TimeZone.current, from: date)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 4)
        XCTAssertEqual(components.day, 22)
    }

    func testDateOnlyRejectsMissingField() {
        XCTAssertNil(TranscriptFrontmatter.date(values: [:]))
    }

    func testReadValuesUsesBoundedPrefix() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptFrontmatterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("meeting.md")
        let raw = """
        ---
        title: "Large Meeting"
        duration: "42:17"
        ---

        \(String(repeating: "body\n", count: 1_000))
        """
        try raw.write(to: url, atomically: true, encoding: .utf8)

        let values = try XCTUnwrap(
            try TranscriptFrontmatter.readValues(from: url, byteLimit: 2 * 1024)
        )

        XCTAssertEqual(values["title"], "Large Meeting")
        XCTAssertEqual(values["duration"], "42:17")
    }

    func testReadValuesContinuesUntilLargeFrontmatterCloses() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptFrontmatterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("long-meeting.md")
        let gapEvents = (0..<3_000)
            .map { "  - \"gap \($0) \(String(repeating: "x", count: 24))\"" }
            .joined(separator: "\n")
        let raw = """
        ---
        capture_type: meeting
        title: "Long Meeting"
        duration: "120:00"
        gap_events:
        \(gapEvents)
        ---

        ## Full Transcript

        Hello.
        """
        try raw.write(to: url, atomically: true, encoding: .utf8)

        let values = try XCTUnwrap(
            try TranscriptFrontmatter.readValues(from: url, byteLimit: 2 * 1024)
        )

        XCTAssertEqual(values["capture_type"], "meeting")
        XCTAssertEqual(values["title"], "Long Meeting")
        XCTAssertEqual(values["duration"], "120:00")
    }

    func testReadDocumentClampsOversizedByteLimitToMaximumFrontmatterLimit() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptFrontmatterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("oversized-frontmatter.md")
        let raw = """
        ---
        title: "Oversized"
        padding: "\(String(repeating: "x", count: TranscriptFrontmatter.maximumFrontmatterByteLimit + 8_192))"
        ---

        Body
        """
        try raw.write(to: url, atomically: true, encoding: .utf8)

        let document = try TranscriptFrontmatter.readDocument(
            from: url,
            byteLimit: TranscriptFrontmatter.maximumFrontmatterByteLimit * 2
        )

        XCTAssertNil(document)
    }

    func testSavedTitleWithQuotesAndBackslashRoundTrips() {
        let title = #"Review "Atlas" \ ops "Q3""#
        let markdown = TranscriptSaver.formatTranscriptMarkdown(
            result: TranscriptionResult(
                micUtterances: [],
                systemUtterances: [],
                duration: 2,
                processingTime: 0.5
            ),
            transcriptId: UUID(uuidString: "00000000-0000-0000-0000-000000000700")!,
            date: Date(timeIntervalSince1970: 0),
            meetingTitle: title
        )

        XCTAssertEqual(TranscriptFrontmatter.values(in: markdown)?["title"], title)
    }

    func testSavedTitleDropsCharactersStrictYAMLReadersReject() {
        // A pasted calendar title with a vertical tab, NUL, a byte-order mark
        // and Unicode line separators.
        let title = "Q4\u{0B}planning\u{00}\u{FEFF}\u{2028}review\u{85}sync\u{2029}notes"
        let markdown = TranscriptSaver.formatTranscriptMarkdown(
            result: TranscriptionResult(
                micUtterances: [],
                systemUtterances: [],
                duration: 2,
                processingTime: 0.5
            ),
            transcriptId: UUID(uuidString: "00000000-0000-0000-0000-000000000701")!,
            date: Date(timeIntervalSince1970: 0),
            meetingTitle: title
        )

        XCTAssertTrue(markdown.contains(#"title: "Q4planning review sync notes""#))
        XCTAssertEqual(TranscriptFrontmatter.values(in: markdown)?["title"], "Q4planning review sync notes")
    }

    func testSavedTitleDropsNoncharactersOutsideYAMLPrintableSet() throws {
        // U+FFFE and U+FFFF sit outside YAML 1.2 `c-printable`; one of them
        // anywhere in the frontmatter makes a strict reader reject the file.
        // Swift string literals reject noncharacter escapes, so build them.
        let fffe = Self.text(0xFFFE), ffff = Self.text(0xFFFF)
        let title = "Plan\(fffe)ning\(ffff) \(ffff)\(fffe)sync\(fffe)\u{0B}\(ffff)call"
        let markdown = TranscriptSaver.formatTranscriptMarkdown(
            result: TranscriptionResult(
                micUtterances: [],
                systemUtterances: [],
                duration: 2,
                processingTime: 0.5
            ),
            transcriptId: UUID(uuidString: "00000000-0000-0000-0000-000000000702")!,
            date: Date(timeIntervalSince1970: 0),
            meetingTitle: title
        )

        let frontmatter = try XCTUnwrap(Self.frontmatterBlock(of: markdown))
        XCTAssertEqual(frontmatter.unicodeScalars.filter { !Self.isYAMLPrintable($0) }.map(\.value), [])
        XCTAssertEqual(TranscriptFrontmatter.values(in: markdown)?["title"], "Planning synccall")
    }

    func testQuotedScalarStaysInsideYAMLPrintableSet() {
        let edges: [UInt32] = [
            0x00, 0x08, 0x0B, 0x1F, 0x7F, 0x80, 0x85, 0x9F,
            0xA0, 0xD7FF, 0xE000, 0xFDD0, 0xFEFF, 0xFFFD,
            0xFFFE, 0xFFFF, 0x10000, 0x1FFFE, 0x10FFFF,
        ]
        for value in edges {
            let quoted = TranscriptFrontmatter.quotedYAMLScalar("a\(Self.text(value))b")
            XCTAssertTrue(
                quoted.unicodeScalars.allSatisfy(Self.isYAMLPrintable),
                "U+\(String(value, radix: 16, uppercase: true)) leaked into \(quoted.debugDescription)"
            )
        }
        // The other noncharacters YAML allows, and printable text outside the BMP, stay.
        let kept = "a\(Self.text(0xFDD0))\(Self.text(0x1FFFE))\(Self.text(0xFFFD))b"
        XCTAssertEqual(TranscriptFrontmatter.yamlPrintable(kept), kept)
    }

    /// YAML 1.2 `c-printable`, written out from the spec.
    private static func isYAMLPrintable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D, 0x20...0x7E, 0x85, 0xA0...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
            return true
        default:
            return false
        }
    }

    private static func text(_ value: UInt32) -> String {
        String(Character(Unicode.Scalar(value)!))
    }

    private static func frontmatterBlock(of markdown: String) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        guard lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") else { return nil }
        return lines[1..<close].joined(separator: "\n")
    }

    func testQuotedScalarKeepsEscapedLineBreaksAndTabs() {
        XCTAssertEqual(TranscriptFrontmatter.quotedYAMLScalar("a\nb\tc\rd"), #""a\nb\tc\rd""#)
    }

    func testUnquoteLeavesUnquotedValuesAlone() {
        XCTAssertEqual(TranscriptFrontmatter.unquoteYAMLScalar(#" Re: "Launch" "#), #"Re: "Launch""#)
        XCTAssertEqual(TranscriptFrontmatter.unquoteYAMLScalar(#""unterminated"#), #""unterminated"#)
        XCTAssertEqual(TranscriptFrontmatter.unquoteYAMLScalar(#""a\nb""#), "a\nb")
    }
}
