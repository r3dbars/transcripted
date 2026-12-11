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

    runSuite("nothing is shown before first-run setup finishes") {
        let rig = WiringRig()
        rig.onboardingCompleted = false
        rig.install()

        let presented = rig.detector.onPromptRequest?(wiringCandidate(id: "wiring-c", reason: .micInput))

        assertEqual(presented, .skipped, "the detector is told the prompt was blocked")
        assertTrue(rig.island.prompt == nil, "the island stays empty")
        assertEqual(rig.shown, [], "no shown event for a prompt nobody saw")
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
    var shown: [String] = []
    var answers: [String] = []

    init() {
        detector.isAutoRecordEnabled = { false }
        detector.frontmostBundleIDProvider = { nil }
        detector.runningBundleIDsProvider = { [] }
        detector.browserWindowTitlesProvider = { _ in [] }
    }

    func install() {
        pill.island = island
        DetectedMeetingPromptWiring(
            onboardingCompleted: { [weak self] in self?.onboardingCompleted ?? false },
            detailOverride: { nil },
            onShown: { [weak self] in self?.shown.append($0.id) },
            onRecord: { [weak self] in self?.answers.append("record:\($0.id)") },
            onDismiss: { [weak self] in self?.answers.append("dismiss:\($0.id)") },
            onExpired: { [weak self] in self?.answers.append("expire:\($0.id)") },
            onRemind: { [weak self] in self?.answers.append("remind:\($0.id)") },
            meetingStates: Empty<MeetingSessionState, Never>().eraseToAnyPublisher(),
            decisionForCandidate: { _ in .prompt },
            onAutoStart: { _ in false }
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
    reason: MeetingPromptReason
) -> MeetingPromptDetector.Candidate {
    let start = Date(timeIntervalSince1970: 2_000)
    return MeetingPromptDetector.Candidate(
        id: id,
        title: "Call detected",
        detail: "Record this call?",
        provider: .zoom,
        reason: reason,
        source: .runtimeApp,
        startDate: start,
        endDate: start.addingTimeInterval(1_800),
        meetingURL: nil,
        suggestedTranscriptTitle: nil,
        callEvidence: .none,
        holdsMicrophone: false,
        isFocusedFrontWindow: false,
        evidenceAge: 0,
        isPlayingCallAudio: false,
        nativeProcessHoldsMicrophone: false
    )
}
