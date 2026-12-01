// SpeakerNamingSheet.swift
// Presents the Meeting speaker naming publisher in the Notch
// island ("Who was on this call?", `NotchIslandSpeakerReviewView`). The
// island calls `request.onComplete(updates.map(SpeakerReviewBridge.coreUpdate))` so Core's
// SpeakerNamingCoordinator can write the names back into the transcript.
// An empty array (Later) keeps the transcript generic and preserves local
// review state for the Speakers page.
// A review that arrives while a meeting records waits until that recording
// stops (`SpeakerReviewPresentationGate`), so it never lands mid-call.
// When the meeting started with a calendar event, its invitees show up as
// name suggestions. They never name anyone on their own.

import AppKit
import Combine
import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
final class SpeakerNamingSheet {

    /// One-shot presenter that watches the task manager's `speakerNamingRequest`
    /// and shows a sheet whenever a new request arrives. Created once at app
    /// launch by `TranscriptedApp` and kept alive for the app lifetime.
    static let shared = SpeakerNamingSheet()

    private var subscription: AnyCancellable?
    private var captureSubscription: AnyCancellable?
    private var latestRequest: SpeakerNamingRequest?
    private var gate = SpeakerReviewPresentationGate()

    /// The review asks "Who was on this call?" in the Notch island.
    weak var island: NotchIslandController?
    /// Open transcript on the island's "Everyone's named".
    var onOpenTranscript: ((URL) -> Void)?
    var onRecordingDeleted: ((_ transcriptID: UUID, _ requestID: UUID) async -> Void)?
    private var islandReviewView: NotchIslandSpeakerReviewView?
    private var islandReviewContent: NotchIslandSpeakerReviewContent?

    /// Wire the presenter to a task manager and to whether a meeting is being
    /// captured. Idempotent — later calls replace the subscriptions.
    func observe(
        requests: AnyPublisher<SpeakerNamingRequest?, Never>,
        meetingCaptureActive: AnyPublisher<Bool, Never> = Just(false).eraseToAnyPublisher()
    ) {
        subscription = requests
            .receive(on: RunLoop.main)
            .sink { [weak self] request in
                guard let self else { return }
                self.latestRequest = request
                self.apply(self.gate.requestChanged(to: request?.id))
            }
        captureSubscription = meetingCaptureActive
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] isActive in
                guard let self else { return }
                self.apply(self.gate.meetingCaptureChanged(isActive: isActive))
            }
    }

    private func apply(_ action: SpeakerReviewPresentationGate.Action) {
        switch action {
        case .keep:
            break
        case .present(let requestID):
            guard let request = latestRequest, request.id == requestID else { return }
            present(request: request)
        case .dismiss:
            dismissCurrentWindowBecauseRequestCleared()
        }
    }

    private func present(request: SpeakerNamingRequest) {
        guard let island else {
            // No island to ask in (never, in the app): leave it for later,
            // like Later. Core keeps the review for the Speakers page.
            gate.windowClosed(requestID: request.id)
            request.onComplete([])
            return
        }
        presentInIsland(request: request, island: island)
    }

    static func meetingTitle(for request: SpeakerNamingRequest) async -> String? {
        await SpeakerNamingMetadata.meetingTitle(for: request)
    }

    static func invitees(for request: SpeakerNamingRequest) async -> (names: [String], remoteVoices: Int?, invitedPeople: Int)? {
        await SpeakerNamingMetadata.invitees(for: request)
    }

    private func dismissCurrentWindowBecauseRequestCleared() {
        // Core clears the request once the island's answers are saved; the
        // island keeps showing "Everyone's named" until it closes itself.
        if let islandReviewView, !islandReviewView.isFinished {
            islandReviewView.reportDismissedIfUnfinished()
            finishIslandReview(requestID: islandReviewView.requestID)
        }
    }

    // MARK: - In the notch island

    private func presentInIsland(request: SpeakerNamingRequest, island: NotchIslandController) {
        if let previous = islandReviewView {
            // A newer review replaces one still on screen; its request is gone.
            previous.reportDismissedIfUnfinished()
            finishIslandReview(requestID: previous.requestID)
        }
        let requestID = request.id
        let view = NotchIslandSpeakerReviewView(request: request)
        let content = NotchIslandSpeakerReviewContent(reviewID: requestID, meetingTitle: nil, stage: .naming)
        view.onDeleteRecording = { [weak self, weak view] in
            guard let self, let view, self.islandReviewView === view else {
                return "This review has changed. Open the recording from Meetings to delete it."
            }
            let root = FileManager.default.meetingSupportDir
            do {
                let payload = try await Task.detached(priority: .userInitiated) {
                    try HomeMeetingDeletion.trashReviewedRecording(
                        transcriptURL: request.transcriptURL, transcriptID: request.transcriptId,
                        meetingsRoot: root
                    )
                }.value
                MeetingAudioPlayback.shared.stopIfActive(attachmentIDs: Set(payload.plan.audioAttachmentIDs))
                // Gone with its recording: clearing the request mustn't report a dismissal.
                view.recordingDeleted = true
                await self.onRecordingDeleted?(request.transcriptId, requestID)
                self.finishIslandReview(requestID: requestID)
                CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: payload.plan.transcriptURLs)
                let urls = payload.plan.transcriptURLs
                Task.detached(priority: .utility) {
                    DictionaryPastMeetingBackupStore.default().removeBackups(forMeetingsAt: urls)
                }
                return nil
            } catch let error as HomeMeetingDeletionError {
                return error.localizedDescription
            } catch {
                return "The recording could not be moved to Trash. Keep it and try again from Meetings."
            }
        }
        view.onLayoutChange = { [weak island] in island?.speakerReviewLayoutChanged() }
        view.onWantsKeyboard = { [weak island] in island?.makeKeyForTyping() }
        view.onLater = { [weak self] updates in
            request.onComplete(updates.map(SpeakerReviewBridge.coreUpdate))
            self?.finishIslandReview(requestID: requestID)
        }
        view.onDone = { [weak self, weak island, weak view] updates, leftForLater in
            request.onComplete(updates.map(SpeakerReviewBridge.coreUpdate))
            guard let self, var content = self.islandReviewContent, content.reviewID == requestID else { return }
            self.gate.windowClosed(requestID: requestID)
            content.stage = .done(leftForLater: leftForLater)
            self.islandReviewContent = content
            island?.showSpeakerReview(content, view: view)
        }
        view.onDoneLingerEnded = { [weak self] in self?.finishIslandReview(requestID: requestID) }
        view.onOpenTranscript = { [weak self] in
            self?.onOpenTranscript?(request.transcriptURL)
            self?.finishIslandReview(requestID: requestID)
        }
        island.speakerReviewHoverHandler = { [weak view] hovered in view?.setHovered(hovered) }
        island.speakerReviewVisibilityHandler = { [weak view] onScreen in view?.setOnScreen(onScreen) }
        islandReviewView = view
        islandReviewContent = content
        island.showSpeakerReview(content, view: view)

        Task { @MainActor [weak self, weak island, weak view] in
            let title = await Self.meetingTitle(for: request)
            guard let self, let view, self.islandReviewView === view,
                  var content = self.islandReviewContent else { return }
            view.setMeetingTitle(title)
            content.meetingTitle = title
            self.islandReviewContent = content
            island?.showSpeakerReview(content, view: view)
        }
        Task { @MainActor [weak self, weak view] in
            guard let invitees = await Self.invitees(for: request),
                  let self, let view, self.islandReviewView === view else { return }
            view.setInvitees(invitees.names, remoteVoicesInMeeting: invitees.remoteVoices, invitedPeople: invitees.invitedPeople)
        }
    }

    private func finishIslandReview(requestID: UUID) {
        gate.windowClosed(requestID: requestID)
        guard islandReviewView?.requestID == requestID else { return }
        islandReviewView?.setOnScreen(false)
        islandReviewView = nil
        islandReviewContent = nil
        island?.speakerReviewHoverHandler = nil
        island?.speakerReviewVisibilityHandler = nil
        island?.showSpeakerReview(nil, view: nil)
    }
}

