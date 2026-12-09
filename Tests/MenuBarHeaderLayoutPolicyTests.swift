import CoreGraphics

func testMenuBarHeaderLayoutPolicy() {
    runSuite("MenuBarHeaderLayoutPolicy keeps warnings below the status line") {
        let recordingWarningTop = MenuBarHeaderLayoutPolicy.warningTop(isReady: true, showsStatus: true) - 1
        assertTrue(
            recordingWarningTop >= MenuBarHeaderLayoutPolicy.statusRowHeight,
            "a warning while recording should start below the status line"
        )

        let warmupWarningTop = MenuBarHeaderLayoutPolicy.warningTop(isReady: false, showsStatus: true) - 1
        assertTrue(
            warmupWarningTop >= MenuBarHeaderLayoutPolicy.detailTop + MenuBarHeaderLayoutPolicy.detailHeight,
            "a warning during warmup should start below the warmup detail text"
        )

        for (isReady, isRecording) in [(true, false), (true, true), (false, false)] {
            let top = MenuBarHeaderLayoutPolicy.warningTop(isReady: isReady, showsStatus: !isReady || isRecording)
            for textHeight in [MenuBarHeaderLayoutPolicy.minWarningTextHeight, MenuBarHeaderLayoutPolicy.maxWarningTextHeight] {
                assertTrue(
                    MenuBarHeaderLayoutPolicy.intrinsicHeight(
                        isReady: isReady,
                        hasWarning: true,
                        isRecording: isRecording,
                        warningTextHeight: textHeight
                    ) >= top + textHeight,
                    "the header should reserve room for the whole warning (ready: \(isReady), recording: \(isRecording), text: \(textHeight))"
                )
            }
        }
    }

    runSuite("MenuBarHeaderLayoutPolicy sizes the warning row to its text") {
        assertEqual(
            MenuBarHeaderLayoutPolicy.warningTextHeight(measured: 13),
            MenuBarHeaderLayoutPolicy.minWarningTextHeight,
            "a one-line warning keeps the two-line row it always had"
        )
        assertEqual(
            MenuBarHeaderLayoutPolicy.warningTextHeight(measured: 38.4),
            39,
            "a three-line warning gets a three-line row, not four"
        )
        assertEqual(
            MenuBarHeaderLayoutPolicy.warningTextHeight(measured: 90),
            MenuBarHeaderLayoutPolicy.maxWarningTextHeight,
            "the row never grows past the label's four-line limit"
        )
        assertTrue(
            MenuBarHeaderLayoutPolicy.intrinsicHeight(
                isReady: true,
                hasWarning: true,
                warningTextHeight: MenuBarHeaderLayoutPolicy.minWarningTextHeight
            ) < MenuBarHeaderLayoutPolicy.intrinsicHeight(
                isReady: true,
                hasWarning: true,
                warningTextHeight: MenuBarHeaderLayoutPolicy.maxWarningTextHeight
            ),
            "a short warning must not reserve the four-line height"
        )
    }

    runSuite("MenuBarHeaderLayoutPolicy shows the header only when it has something to say") {
        assertEqual(
            MenuBarHeaderLayoutPolicy.intrinsicHeight(isReady: true, hasWarning: false),
            0,
            "a ready, quiet, idle header should take no space"
        )
        assertEqual(
            MenuBarHeaderLayoutPolicy.intrinsicHeight(isReady: true, hasWarning: false, isRecording: true),
            MenuBarHeaderLayoutPolicy.recordingIntrinsicHeight,
            "an active meeting recording must make the header visible"
        )
        assertTrue(
            MenuBarHeaderLayoutPolicy.intrinsicHeight(isReady: true, hasWarning: true)
                < MenuBarHeaderLayoutPolicy.intrinsicHeight(isReady: true, hasWarning: true, isRecording: true),
            "a warning on its own should not reserve space for a status line"
        )
        assertEqual(
            MenuBarHeaderLayoutPolicy.intrinsicHeight(isReady: false, hasWarning: false),
            MenuBarHeaderLayoutPolicy.nonReadyIntrinsicHeight,
            "warmup should show its status, progress, and detail"
        )
    }

    runSuite("A failed warmup removes the progress space and keeps room for its detail") {
        let detailBottom = MenuBarHeaderLayoutPolicy.warmupDetailTop(showsProgress: false)
            + MenuBarHeaderLayoutPolicy.detailHeight
        let failedHeight = MenuBarHeaderLayoutPolicy.intrinsicHeight(
            isReady: false, hasWarning: false, showsProgress: false
        )
        assertEqual(failedHeight, detailBottom, "the failure explanation should fit")
        assertTrue(
            failedHeight < MenuBarHeaderLayoutPolicy.nonReadyIntrinsicHeight,
            "a failed warmup should have no empty progress row"
        )
        assertTrue(
            MenuBarHeaderLayoutPolicy.warningTop(isReady: false, showsStatus: true, showsProgress: false) > detailBottom,
            "the shortcut warning should sit below the failure explanation"
        )
    }

    runSuite("A recording that hides the status line keeps the warmup block at the top") {
        assertEqual(
            MenuBarHeaderLayoutPolicy.warmupProgressTop(showsWarmupStatus: false),
            0,
            "with no status line the progress bar should start at the top, not under an empty strip"
        )
        assertEqual(
            MenuBarHeaderLayoutPolicy.warmupProgressTop(),
            MenuBarHeaderLayoutPolicy.progressTop,
            "with a status line the progress bar stays under it"
        )
        let hiddenDetailTop = MenuBarHeaderLayoutPolicy.warmupDetailTop(showsProgress: true, showsWarmupStatus: false)
        assertTrue(
            hiddenDetailTop >= 8,
            "the detail should still sit below the progress bar"
        )
        let hiddenHeight = MenuBarHeaderLayoutPolicy.intrinsicHeight(
            isReady: false, hasWarning: false, showsWarmupStatus: false
        )
        assertEqual(
            hiddenHeight,
            hiddenDetailTop + MenuBarHeaderLayoutPolicy.detailHeight,
            "the header height should match where the detail is laid out"
        )
        assertTrue(
            hiddenHeight < MenuBarHeaderLayoutPolicy.nonReadyIntrinsicHeight,
            "no room should be reserved for a status line that isn't shown"
        )
        let warningTop = MenuBarHeaderLayoutPolicy.warningTop(
            isReady: false, showsStatus: false, showsWarmupStatus: false
        )
        assertTrue(warningTop > hiddenDetailTop + MenuBarHeaderLayoutPolicy.detailHeight, "a warning sits below the detail")
        assertTrue(
            MenuBarHeaderLayoutPolicy.intrinsicHeight(
                isReady: false, hasWarning: true, showsWarmupStatus: false
            ) >= warningTop + MenuBarHeaderLayoutPolicy.minWarningTextHeight,
            "the header should reserve room for the whole warning"
        )
    }
}
