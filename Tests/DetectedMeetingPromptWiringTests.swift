// DetectedMeetingPromptWiringTests.swift
// The app connects the meeting prompt detector to the call prompt on the island
// through DetectedMeetingPromptWiring. These tests install that wiring on a real
// detector and a real pill controller, then drive the detector's own hook and the
// island's buttons, so a dropped connection fails here instead of shipping with
// the suite green.

import Combine
import Foundation

@MainActor
func testDetectedMeetingPromptWiring() async {
    guard #available(macOS 14.0, *) else { return }

    runSuite("a detected call reaches the island and reports that it was shown") {
        let rig = WiringRig()
        rig.install()

        let candidate = wiringCandidate(id: "wiring-a", reason: .micInput)
        let presented = rig.detector.onPromptRequest?(candidate)

        assertEqual(presented, .presented, "the detector hook reports the prompt as shown")
        assertEqual(rig.shown, ["wiring-a"], "the app is told which prompt reached the island")
        assertEqual(
            rig.island.prompt,
            NotchIslandCallPromptContent(title: candidate.title, detail: candidate.detail, secondsLeft: 60),
            "an ad-hoc call gets the longer timeout and its own detail line"
        )
    }

    runSuite("the detail override replaces the candidate's detail line") {
        let rig = WiringRig()
        rig.detailOverride = "Mic only"
        rig.install()

        _ = rig.detector.onPromptRequest?(wiringCandidate(id: "wiring-b", reason: .calendarNearby))

        assertEqual(rig.island.prompt?.detail, "Mic only", "the override reaches the island")
        assertEqual(rig.island.prompt?.secondsLeft, 60, "a calendar prompt stays up a full minute")
    }

    runSuite("nothing is shown before first-run setup finishes") {
        let rig = WiringRig()
        rig.onboardingCompleted = false
        rig.install()

        let presented = rig.detector.onPromptRequest?(wiringCandidate(id: "wiring-c", reason: .micInput))

        assertEqual(presented, .skipped, "the detector is told the prompt was blocked")
        assertTrue(rig.island.prompt == nil, "the island stays empty")
        assertEqual(rig.shown, [], "no shown event for a prompt nobody saw")
    }

    runSuite("a prompt with no island is not reported as shown") {
        let rig = WiringRig()
        rig.install()
        rig.pill.island = nil

        let presented = rig.detector.onPromptRequest?(wiringCandidate(id: "wiring-d", reason: .micInput))

        assertEqual(presented, .skipped, "with no island there is nowhere to show it")
        assertEqual(rig.shown, [], "no shown event")
    }

    runSuite("each island answer reaches its own app callback") {
        let rig = WiringRig()
        rig.install()
        let candidate = wiringCandidate(id: "wiring-e", reason: .micInput)

        _ = rig.detector.onPromptRequest?(candidate)
        rig.island.callActionHandler?(.callRecord)
        _ = rig.detector.onPromptRequest?(candidate)
        rig.island.callActionHandler?(.callDismiss)
        _ = rig.detector.onPromptRequest?(candidate)
        rig.island.callActionHandler?(.callRemind)

        assertEqual(rig.answers, ["record:wiring-e", "dismiss:wiring-e", "remind:wiring-e"], "Record, Not now and Remind soon each land once")
    }

    runSuite("a prompt still on the island is not shown a second time") {
        let rig = WiringRig()
        rig.install()
        let candidate = wiringCandidate(id: "wiring-g", reason: .micInput)

        let first = rig.detector.onPromptRequest?(candidate)
        let again = rig.detector.onPromptRequest?(candidate)

        assertEqual(first, .presented, "the first request shows the prompt")
        assertEqual(again, .presented, "the detector is told it is still showing")
        assertEqual(rig.shown, ["wiring-g"], "one prompt on screen is one shown event")
    }

    runSuite("a meeting started another way takes the call prompt down unanswered") {
        for (state, takesDown) in [
            (MeetingSessionState.startingRecording, true),
            (.recording, true),
            (.transcribing, false),
            (.ready, false),
        ] {
            let rig = WiringRig()
            rig.install()
            _ = rig.detector.onPromptRequest?(wiringCandidate(id: "wiring-h", reason: .micInput))

            rig.meetingStates.send(state)

            assertEqual(rig.island.prompt == nil, takesDown,
                        "\(state.diagnosticName): the prompt is \(takesDown ? "taken down" : "kept")")
            assertEqual(rig.answers, [], "taking the prompt down is not a Not now, Record, Remind or expiry")
        }
    }

    runSuite("the expiry callback is the app's") {
        let rig = WiringRig()
        rig.install()
        let candidate = wiringCandidate(id: "wiring-f", reason: .micInput)

        rig.pill.onExpired?(candidate)

        assertEqual(rig.answers, ["expire:wiring-f"], "an unanswered prompt reports expiry to the app")
    }
}

@available(macOS 14.0, *)
@MainActor
private final class WiringRig {
    let detector = MeetingPromptDetector(
        calendarAccessGranted: { false },
        calendarEventSnapshots: [],
        refreshesCalendarEventSnapshots: false,
        fetchCalendarEventSnapshots: { _, _ in [] },
        learnedBackoffDefaults: nil,
        meetingShortcutDisplay: { "⌥M" }
    )
    let pill = CapturePillController()
    let island = WiringFakeIsland()
    var onboardingCompleted = true
    var detailOverride: String?
    var shown: [String] = []
    var answers: [String] = []
    let meetingStates = PassthroughSubject<MeetingSessionState, Never>()

    init() {
        detector.frontmostBundleIDProvider = { nil }
        detector.runningBundleIDsProvider = { [] }
        detector.browserWindowTitlesProvider = { _ in [] }
    }

    func install() {
        pill.island = island
        DetectedMeetingPromptWiring(
            onboardingCompleted: { [weak self] in self?.onboardingCompleted ?? false },
            detailOverride: { [weak self] in self?.detailOverride },
            onShown: { [weak self] in self?.shown.append($0.id) },
            onRecord: { [weak self] in self?.answers.append("record:\($0.id)") },
            onDismiss: { [weak self] in self?.answers.append("dismiss:\($0.id)") },
            onExpired: { [weak self] in self?.answers.append("expire:\($0.id)") },
            onRemind: { [weak self] in self?.answers.append("remind:\($0.id)") },
            meetingStates: meetingStates.eraseToAnyPublisher()
        ).install(on: detector, pill: pill)
    }
}

@MainActor
private final class WiringFakeIsland: NotchIslandCallPromptPresenting {
    var callActionHandler: ((NotchIslandAction) -> Void)?
    var callHoverHandler: ((Bool) -> Void)?
    var callVisibilityHandler: ((Bool) -> Void)?
    var prompt: NotchIslandCallPromptContent?
    func updateCallPrompt(_ content: NotchIslandCallPromptContent?) { prompt = content }
    func updateCallPromptSeconds(_ secondsLeft: Int) { prompt?.secondsLeft = secondsLeft }
}

@available(macOS 14.0, *)
@MainActor
private func wiringCandidate(
    id: String,
    reason: MeetingPromptReason,
    source: MeetingPromptSource = .runtimeApp,
    provider: MeetingPromptProvider = .zoom
) -> MeetingPromptDetector.Candidate {
    let start = Date(timeIntervalSince1970: 2_000)
    return MeetingPromptDetector.Candidate(
        id: id,
        title: "Call detected",
        detail: "Record this call?",
        provider: provider,
        reason: reason,
        source: source,
        startDate: start,
        endDate: start.addingTimeInterval(1_800),
        meetingURL: nil,
        suggestedTranscriptTitle: nil
    )
}
