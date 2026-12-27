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

    runSuite("Following holds still while the playing line is easy to read") {
        // A 600 pt tall view scrolled to 1,000: the calm band is 1,072 to 1,444.
        func scrolls(top: Double?, bottom: Double?) -> Bool {
            MeetingPagePresentation.needsFollowScroll(
                lineTop: top, lineBottom: bottom, visibleTop: 1_000, visibleHeight: 600
            )
        }
        assertFalse(scrolls(top: 1_200, bottom: 1_230), "a line mid-page must not move the page")
        assertTrue(scrolls(top: 1_430, bottom: 1_460), "a line running out of the band must be brought back")
        assertTrue(scrolls(top: 1_010, bottom: 1_040), "a line above the band must be brought back")
        assertTrue(scrolls(top: nil, bottom: nil), "a line that isn't drawn yet must always be scrolled to")
    }

    runSuite("Following glides to near lines and jumps to far ones") {
        assertFalse(MeetingPagePresentation.scrollIsJump(from: 10, to: 11))
        assertTrue(MeetingPagePresentation.scrollIsJump(from: 10, to: 300))
        assertTrue(MeetingPagePresentation.scrollIsJump(from: nil, to: 3), "a clicked time has nothing to glide from")
    }
}
