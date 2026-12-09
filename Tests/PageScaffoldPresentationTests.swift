// PageScaffoldPresentationTests.swift
// The one-line status sentence under every page title: plain words, amber
// only for a clause that needs the person, nothing when there is nothing to say.

import Foundation

func testPageScaffoldPresentation() {
    runSuite("PageStatus — one plain sentence") {
        let status = PageStatus.make(plain: "Voices stay on this Mac.")
        assertEqual(status?.plainText, "Voices stay on this Mac.", "a plain status reads as its sentence")
        assertEqual(status?.clauses.map(\.needsAttention), [false], "a plain clause is not amber")
    }

    runSuite("PageStatus — an attention clause follows the plain one") {
        let status = PageStatus.make(plain: "142 meetings", attention: "3 voices to name")
        assertEqual(
            status?.plainText,
            "142 meetings \u{00B7} 3 voices to name",
            "clauses join with a middle dot"
        )
        assertEqual(
            status?.clauses.map(\.needsAttention),
            [false, true],
            "only the clause that needs the person is attention"
        )
    }

    runSuite("PageStatus — attention alone is the whole sentence") {
        let status = PageStatus.make(attention: "1 meeting couldn't finish")
        assertEqual(status?.plainText, "1 meeting couldn't finish", "no leading separator")
        assertEqual(status?.clauses.map(\.needsAttention), [true], "the lone clause is attention")
    }

    runSuite("PageStatus — blank clauses leave no status") {
        assertNil(PageStatus.make(), "a page with nothing to say shows no status line")
        assertNil(PageStatus.make(plain: "   ", attention: "\n"), "whitespace is not a clause")
        assertEqual(
            PageStatus.make(plain: "  38 people  ", attention: "")?.plainText,
            "38 people",
            "a blank clause is dropped and the rest is trimmed"
        )
    }

    runSuite("PageScaffoldLayout — one rhythm for every page") {
        assertEqual(PageScaffoldLayout.contentSpacing, 24, "title block to content")
        assertEqual(PageScaffoldLayout.statusSpacing, 8, "title row to status line")
        assertEqual(PageScaffoldLayout.controlSpacing, 8, "between the title and its controls")
    }
}
