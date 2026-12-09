import CoreGraphics

/// Layout for the menu bar header. The header has no title; it only takes
/// space when it has something to say: a status line (recording, making a
/// transcript, or warmup progress) and/or a shortcut warning.
enum MenuBarHeaderLayoutPolicy {
    /// The warning row is as tall as its text: two lines (the Accessibility
    /// warning) up to four (`maximumNumberOfLines`, the Secure Keyboard Entry
    /// notice). A fixed four-line row left short warnings sitting on empty space.
    ///
    /// Sized for the shared text roles: the status line is `meta` (12 pt,
    /// about 15 pt tall) and the detail and warning text `small` (11 pt,
    /// about 13.5 pt a line), so two lines need 28 pt, four need 56.
    static let minWarningTextHeight: CGFloat = 28
    static let maxWarningTextHeight: CGFloat = 58
    static let statusRowHeight: CGFloat = 20
    static let statusLabelHeight: CGFloat = 17
    static let progressTop: CGFloat = 21
    static let detailTop: CGFloat = 33
    /// The warmup detail's two lines.
    static let detailHeight: CGFloat = 28
    static let nonReadyIntrinsicHeight: CGFloat = detailTop + detailHeight
    static let recordingIntrinsicHeight: CGFloat = statusRowHeight

    /// Where the warmup progress bar starts: under the status line, or at the
    /// top when a steady recording or a save hides that line, so the bar
    /// never sits under an empty strip.
    static func warmupProgressTop(showsWarmupStatus: Bool = true) -> CGFloat {
        showsWarmupStatus ? progressTop : 0
    }

    static func warmupDetailTop(showsProgress: Bool, showsWarmupStatus: Bool = true) -> CGFloat {
        let top = showsProgress ? detailTop : progressTop
        return showsWarmupStatus ? top : top - progressTop
    }

    /// Where the warning starts: at the top when it is the only thing in the
    /// header, otherwise below the status line or the warmup block.
    static func warningTop(
        isReady: Bool,
        showsStatus: Bool,
        showsProgress: Bool = true,
        showsWarmupStatus: Bool = true
    ) -> CGFloat {
        if !isReady {
            return warmupDetailTop(showsProgress: showsProgress, showsWarmupStatus: showsWarmupStatus)
                + detailHeight + 4
        }
        return showsStatus ? statusRowHeight + 2 : 2
    }

    /// The warning row's height for text measured at `measured` points tall.
    static func warningTextHeight(measured: CGFloat) -> CGFloat {
        min(max(measured.rounded(.up), minWarningTextHeight), maxWarningTextHeight)
    }

    static func intrinsicHeight(
        isReady: Bool,
        hasWarning: Bool,
        isRecording: Bool = false,
        warningTextHeight: CGFloat = minWarningTextHeight,
        showsProgress: Bool = true,
        showsWarmupStatus: Bool = true
    ) -> CGFloat {
        if hasWarning {
            let top = warningTop(
                isReady: isReady,
                showsStatus: isRecording,
                showsProgress: showsProgress,
                showsWarmupStatus: showsWarmupStatus
            )
            return top + warningTextHeight + 2
        }
        if isReady {
            return isRecording ? recordingIntrinsicHeight : 0
        }
        return warmupDetailTop(showsProgress: showsProgress, showsWarmupStatus: showsWarmupStatus) + detailHeight
    }
}
