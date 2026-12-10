import Foundation

/// Which buttons a Home failure alert shows.
enum HomeFailureAlertButtons: Equatable {
    /// One button that only closes the alert: nothing to retry or copy.
    case acknowledgeOnly
    /// The action (or OK) plus Dismiss / Copy Details.
    case actionAndSecondary
}

enum HomeActionFailureCopy {
    static let retryTitle = "Try again"
    static let detailsTitle = "Copy Details"
    static let acknowledgeTitle = "OK"

    /// Alert titles for a failed meeting delete or rename. Every catch reads
    /// them from here so one branch can't keep older "Could not" wording.
    static let deleteMeetingTitle = "Couldn't delete meeting"
    static let renameMeetingTitle = "Couldn't rename meeting"

    /// A failure with nothing to retry and no details to copy closes with a
    /// single OK; a second button would do the same thing.
    static func buttons(canRetry: Bool, hasDetails: Bool) -> HomeFailureAlertButtons {
        canRetry || hasDetails ? .actionAndSecondary : .acknowledgeOnly
    }

    static func message(forFailureTitle title: String) -> String {
        let normalized = title.lowercased()

        if normalized.contains("rename") {
            return "Transcripted couldn't rename this meeting. Check that the file is still in your capture folder, then try again."
        }

        if normalized.contains("delete dictation") {
            return "Transcripted couldn't remove this dictation. Check that your dictation file is available, then try again."
        }

        if normalized.contains("delete") || normalized.contains("dismiss") || normalized.contains("remove") {
            return "Transcripted couldn't remove this item. Check that your capture folder is available, then try again."
        }

        return "Transcripted couldn't finish that action. Check that your capture folder is available, then try again."
    }

    /// What a failed meeting rename says. Most failures get the general
    /// "check the capture folder" line, but a meeting that is being
    /// re-transcribed, or one Transcripted doesn't manage, says that instead:
    /// checking the folder can't help with either.
    static func renameFailureMessage(for error: Error) -> String {
        if let renameError = error as? HomeMeetingRenameError,
           renameError == .retranscriptionInProgress || renameError == .notOwnedMeeting,
           let description = renameError.errorDescription {
            return description
        }
        return message(forFailureTitle: renameMeetingTitle)
    }
}
