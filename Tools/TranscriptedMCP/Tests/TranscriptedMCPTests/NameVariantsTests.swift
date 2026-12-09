import XCTest
@testable import transcripted_mcp

final class NameVariantsTests: XCTestCase {
    func testExpandMike() {
        let expanded = NameVariants.expandName("Mike")
        XCTAssertTrue(expanded.contains("michael"))
        XCTAssertTrue(expanded.contains("mike"))
        XCTAssertTrue(expanded.contains("mikey"))
    }

    func testExpandWithLastName() {
        let expanded = NameVariants.expandName("Mike Smith")
        XCTAssertTrue(expanded.contains("michael smith"))
        XCTAssertTrue(expanded.contains("mike smith"))
        XCTAssertTrue(expanded.contains("michael"))
    }

    func testExpandUnknownName() {
        let expanded = NameVariants.expandName("Zara")
        XCTAssertEqual(expanded, ["zara"])
    }

    func testExpandEmptyString() {
        let expanded = NameVariants.expandName("")
        XCTAssertTrue(expanded.isEmpty)
    }

    func testExpandWhitespaceOnly() {
        let expanded = NameVariants.expandName("   ")
        XCTAssertTrue(expanded.isEmpty)
    }

    func testSteveStevenStephenAreOneFamily() {
        // A bulk test-fixture rename once rewrote this real nickname table.
        XCTAssertTrue(NameVariants.areNameVariants("Steve", "Stephen"))
        XCTAssertTrue(NameVariants.areNameVariants("Stephen", "Steven"))
        XCTAssertFalse(NameVariants.areNameVariants("Steve", "Priya"))
    }

    func testAreVariantsSymmetric() {
        XCTAssertEqual(
            NameVariants.areNameVariants("Mike", "Michael"),
            NameVariants.areNameVariants("Michael", "Mike")
        )
    }

    func testAreVariantsTrue() {
        XCTAssertTrue(NameVariants.areNameVariants("Mike", "Michael"))
        XCTAssertTrue(NameVariants.areNameVariants("Jen", "Jennifer"))
        XCTAssertTrue(NameVariants.areNameVariants("Bob", "Robert"))
    }

    func testAreVariantsFalse() {
        XCTAssertFalse(NameVariants.areNameVariants("Mike", "Jennifer"))
        XCTAssertFalse(NameVariants.areNameVariants("Zara", "Quinn"))
    }

    func testSubstringMatch() {
        XCTAssertTrue(NameVariants.areNameVariants("Marques Brownlee", "Marques"))
    }

    func testCaseInsensitive() {
        let expanded = NameVariants.expandName("MIKE")
        XCTAssertTrue(expanded.contains("michael"))
    }

    // MARK: - Speaker matching

    func testSpeakerMatcherFindsWholeNamesNotSubstrings() {
        let dan = SpeakerNameMatcher("Dan")
        XCTAssertTrue(dan.matches("Dan"))
        XCTAssertTrue(dan.matches("dan reyes"))
        XCTAssertTrue(dan.matches("Daniel Reyes"), "a nickname variant still counts")
        XCTAssertFalse(dan.matches("Jordan"), "Dan is not inside Jordan")
        XCTAssertFalse(dan.matches("Jordan Price"))
        XCTAssertFalse(dan.matches("Dana Holt"))
    }

    func testSpeakerMatcherFindsALastNameAsAWholeWord() {
        let reyes = SpeakerNameMatcher("Reyes")
        XCTAssertTrue(reyes.matches("Dan Reyes"))
        XCTAssertFalse(reyes.matches("Dan Reyesford"))
    }

    func testSpeakerMatcherKeepsAFullNameToThatPerson() {
        let mikeSmith = SpeakerNameMatcher("Mike Smith")
        XCTAssertTrue(mikeSmith.matches("Mike Smith"))
        XCTAssertTrue(mikeSmith.matches("Michael Smith"))
        XCTAssertTrue(mikeSmith.matches("Mike"), "a label that is just the first name may be the same person")
        XCTAssertFalse(mikeSmith.matches("Mike Jones"), "another Mike is another person")
        XCTAssertFalse(mikeSmith.matches("Michael Jones"))
    }

    func testSpeakerMatcherSQLTreatsWildcardsAsText() {
        let condition = SpeakerNameMatcher("100%_x").sqlCondition(column: "label")
        XCTAssertTrue(condition.bindings.contains("100\\%\\_x %"), "LIKE wildcards are escaped: \(condition.bindings)")
        XCTAssertTrue(condition.sql.contains("ESCAPE"))
    }
}
