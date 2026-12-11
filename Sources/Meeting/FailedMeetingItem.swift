// FailedMeetingItem.swift
// The failed-meeting row that `FailedMeetingPresentation.item(from:)` builds
// and Home renders. Kept out of FailedMeetingStore.swift so it compiles in the
// fast-test runner without the @MainActor store or MeetingSessionController.

import Foundation

struct FailedMeetingItem: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let title: String
    let detail: String
    let meta: String
    let failureKind: MeetingFailureKind
    let isRetryable: Bool
    let isRetrying: Bool
    let hasAudioFiles: Bool
    let audioURLs: [URL]
    var usableAudio: FailedMeetingUsableAudio = .unknown
}
