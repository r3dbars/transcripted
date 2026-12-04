import Foundation
import XCTest
import TranscriptedCaptureKit
@testable import transcripted_cli

/// Promises of `add-dictionary-words`: "heard -> Term" and bare terms become
/// the same additions the MCP tool sends, and the output says what happened
/// to each word.
final class DictionaryCommandTests: XCTestCase {
    func testArgumentsBecomeAdditions() {
        XCTAssertEqual(
            DictionaryCommandInput.additions(from: ["Kubernetes", "post hog -> PostHog"]),
            [
                CustomDictionaryAddition(term: "Kubernetes"),
                CustomDictionaryAddition(term: " PostHog", heard: "post hog "),
            ]
        )
    }

    func testTextOutputNamesEachOutcome() {
        let report = CustomDictionaryAddReport(
            results: [
                CustomDictionaryAddResult(term: "Kubernetes", heard: nil, outcome: .added, existingFix: nil),
                CustomDictionaryAddResult(term: "PostHog", heard: "post hog", outcome: .alreadyPresent, existingFix: nil),
                CustomDictionaryAddResult(term: "Grafana", heard: "graph ana", outcome: .conflict, existingFix: "Graphana"),
            ],
            entryCount: 7,
            maxEntries: 200
        )
        XCTAssertEqual(DictionaryCommandOutput.text(report), """
        added: Kubernetes
        already there: post hog -> PostHog
        left alone: graph ana already becomes Graphana
        Dictionary: 7 of 200 rules.
        """)
    }
}
