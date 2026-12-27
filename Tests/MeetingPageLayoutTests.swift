import Foundation

func testMeetingPageLayout() {
    runSuite("Long meetings draw only the lines near the screen") {
        // Every drawn line costs time on the main thread each time focus
        // moves, so an hour-long meeting must never draw them all at once.
        for lineCount in [150, 300, 700, 2_000] {
            assertFalse(
                MeetingPagePresentation.laysOutEagerly(lineCount: lineCount),
                "\(lineCount) lines must be drawn as they scroll into view"
            )
        }
    }

    runSuite("Short meetings draw at once, so following glides to exact lines") {
        for lineCount in [0, 1, 40] {
            assertTrue(MeetingPagePresentation.laysOutEagerly(lineCount: lineCount))
        }
    }
}
