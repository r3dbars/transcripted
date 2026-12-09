import SwiftUI
import TranscriptedCore

enum HomeMeetingListItem: Identifiable {
    case saved(RecentMeetingItem)
    case failed(MeetingSessionController.FailedMeetingItem)

    var id: String {
        switch self {
        case .saved(let item):
            return "saved-\(item.id)"
        case .failed(let item):
            return "failed-\(item.id.uuidString)"
        }
    }

    /// Home's list order and day grouping (imports by import time).
    var date: Date {
        switch self {
        case .saved(let item):
            return item.listDate
        case .failed(let item):
            return item.timestamp
        }
    }
}

struct HomeDeleteConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    let perform: () -> Void

    init(
        title: String,
        message: String,
        confirmTitle: String = "Delete",
        perform: @escaping () -> Void
    ) {
        self.title = title
        self.message = message
        self.confirmTitle = confirmTitle
        self.perform = perform
    }
}

struct HomeDeleteFailure: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let retryTitle: String
    let details: String?
    /// nil when retrying can't help; the alert then closes with one OK.
    let retry: (() -> Void)?

    init(
        title: String,
        message: String,
        retryTitle: String = HomeActionFailureCopy.retryTitle,
        details: String? = nil,
        retry: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.retryTitle = retryTitle
        self.details = details
        self.retry = retry
    }
}

extension HomeDeleteFailure {
    /// The shared Home failure alert. A failure with nothing to retry and no
    /// details closes with a single OK; otherwise the action sits beside
    /// Dismiss, or Copy Details when there are details.
    func alert(copyDetails: @escaping (String) -> Void) -> Alert {
        if HomeActionFailureCopy.buttons(canRetry: retry != nil, hasDetails: details != nil) == .acknowledgeOnly {
            return Alert(
                title: Text(title),
                message: Text(message),
                dismissButton: .default(Text(retryTitle))
            )
        }
        return Alert(
            title: Text(title),
            message: Text(message),
            primaryButton: .default(Text(retryTitle)) {
                retry?()
            },
            secondaryButton: .cancel(Text(details == nil ? "Dismiss" : HomeActionFailureCopy.detailsTitle)) {
                if let details {
                    copyDetails(details)
                }
            }
        )
    }
}

// MARK: - Canvas header

struct HomeAttentionIssue: Identifiable {
    enum Destination {
        case failedMeetings
        case speakers
        case privacy
        case models
    }

    let id: String
    let title: String
    let destination: Destination
}
// MARK: - Activity rows

enum HomeActivityRowFormatting {
    /// The Mac's own short time (12- or 24-hour, as set), the same style the
    /// Meetings cards use through `MeetingsPageClock`.
    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()
}
