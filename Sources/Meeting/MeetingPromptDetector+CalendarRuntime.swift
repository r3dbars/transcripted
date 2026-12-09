import AppKit
import EventKit
import Foundation

@available(macOS 14.0, *)
extension MeetingPromptDetector {
    // Members here that drop `private` do so only because another
    // MeetingPromptDetector file uses them; treat them as private to the type.

    /// The calendar title a new recording takes. One started from a detected
    /// call's prompt takes it only from an event for that call's provider, so
    /// a FaceTime call never borrows a Zoom event's title; a browser call we
    /// could not name could be any provider, so it takes none.
    func currentSuggestedTranscriptTitle(for detectedCall: Candidate? = nil, now: Date = Date()) -> String? {
        guard calendarAccessGranted() else { return nil }
        let adHocCall = detectedCall.flatMap { $0.reason.isAdHocCallSignal ? $0 : nil }
        if adHocCall?.isGenericBrowserCall == true { return nil }
        return upcomingCalendarCandidates(
            now: now,
            runningBundleIDs: [],
            frontmostBundleID: nil
        )
        .filter { adHocCall == nil || $0.candidate.provider == adHocCall?.provider }
        .sorted(by: sortCandidates)
        .lazy
        .compactMap(\.candidate.suggestedTranscriptTitle)
        .first
    }

    func installWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }

        let names: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification
        ]

        workspaceObservers = names.map { name in
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                Task { @MainActor [weak self] in
                    guard let app else { return }
                    // Off the main thread: a just-launched app's first
                    // bundle ID read can block on LaunchServices.
                    let bundleIdentifier = await RunningApplicationsReader.bundleIdentifier(of: app)
                    self?.handleWorkspaceApplication(bundleIdentifier: bundleIdentifier)
                }
            }
        }
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let app,
                      let bundleIdentifier = await RunningApplicationsReader.bundleIdentifier(of: app) else { return }
                self?.noteCallShortcutTermination(bundleID: bundleIdentifier)
            }
        })
    }

    private func handleWorkspaceApplication(bundleIdentifier: String?) {
        guard let bundleIdentifier else { return }
        if let provider = provider(forBundleIdentifier: bundleIdentifier),
           provider.supportsNativeRuntimePrompt {
            recentNativeActivity[provider] = Date()
            scheduleEvaluation()
        }
        // A calendar link opens the Meet shortcut. Remember that activation
        // even though the shortcut is not a native runtime app: its mic is
        // the main browser's helper, and the shortcut is the call.
        guard MeetingPromptProvider.isBrowserBundleID(bundleIdentifier) else { return }
        ensureCallShortcutLookup(bundleIdentifier, activatedAt: Date())
    }

    func seedNativeActivityIfNeeded(frontmostBundleID: String?, now: Date) {
        guard let frontmostBundleID,
              let provider = provider(forBundleIdentifier: frontmostBundleID),
              provider.supportsNativeRuntimePrompt,
              recentNativeActivity[provider] == nil else { return }

        recentNativeActivity[provider] = now
    }

    func runtimeReminderCandidates(
        now: Date,
        runningBundleIDs: Set<String>,
        frontmostBundleID: String?
    ) -> [ScoredCandidate] {
        MeetingPromptProvider.allCases.compactMap { provider in
            guard provider.supportsRuntimeOnlyPrompt else { return nil }
            guard provider.activeBundleIdentifiers.contains(where: runningBundleIDs.contains) else { return nil }
            // The provider-wide quiet, or the reminder's own quiet left over
            // after a call's quiet was cut at hang-up.
            var cooldown: String?
            var quiet = false
            if let suppressedUntil = runtimeSuppressedUntil[provider], suppressedUntil > now {
                (quiet, cooldown) = (true, runtimeSuppressionReasons[provider])
            } else if let reminder = openAppReminderQuiet[provider], reminder.until > now {
                (quiet, cooldown) = (true, reminder.reason)
            }
            if quiet {
                recordSuppression(
                    candidate: runtimeCandidate(for: provider, now: now),
                    reason: cooldown == MeetingPromptSuppressionReason.declinedThisCall.rawValue ? .declinedThisCall : .runtimeSuppressed,
                    now: now,
                    cooldownReason: cooldown
                )
                return nil
            }

            let isFrontmost = frontmostBundleID.map(provider.activeBundleIdentifiers.contains) ?? false
            guard let presentation = MeetingPromptHeuristics.runtimePresentation(
                providerName: provider.displayName,
                isFrontmost: isFrontmost,
                lastActiveAt: recentNativeActivity[provider],
                now: now,
                meetingShortcut: meetingShortcutDisplay()
            ) else { return nil }

            return ScoredCandidate(
                candidate: runtimeCandidate(
                    for: provider,
                    now: now,
                    title: presentation.title,
                    detail: presentation.detail,
                    sourceApp: Self.nativeSourceApp(in: runningBundleIDs, provider: provider, frontmostBundleID: frontmostBundleID)
                ),
                score: presentation.score
            )
        }
    }

    private func runtimeCandidate(
        for provider: MeetingPromptProvider,
        now: Date,
        title: String? = nil,
        detail: String? = nil,
        sourceApp: String? = nil
    ) -> Candidate {
        Candidate(
            id: "runtime:\(provider.rawValue)",
            title: title ?? "\(provider.displayName) is open",
            detail: detail ?? MeetingPromptHeuristics.runtimeReminderDetail(meetingShortcut: meetingShortcutDisplay()),
            provider: provider,
            reason: MeetingPromptHeuristics.reason(for: .runtimeApp, hasRuntimeContext: false),
            source: .runtimeApp,
            startDate: now,
            endDate: now.addingTimeInterval(MeetingPromptHeuristics.runtimeReminderSnoozeInterval),
            meetingURL: nil,
            suggestedTranscriptTitle: nil,
            sourceApp: sourceApp
        )
    }

    func upcomingCalendarCandidates(
        now: Date,
        runningBundleIDs: Set<String>,
        frontmostBundleID: String?
    ) -> [ScoredCandidate] {
        let runtimeSnapshot = MeetingPromptRuntimeSnapshot(
            runningBundleIDs: runningBundleIDs,
            frontmostBundleID: frontmostBundleID,
            recentNativeActivity: recentNativeActivity,
            runtimeSuppressedUntil: runtimeSuppressedUntil
        )

        return MeetingPromptCalendarScoring.calendarCandidates(
            from: calendarEventSnapshots,
            now: now,
            runtimeSnapshot: runtimeSnapshot
        )
        .map { ScoredCandidate(candidate: $0.candidate, score: $0.score) }
    }

    private func provider(forBundleIdentifier bundleIdentifier: String) -> MeetingPromptProvider? {
        MeetingPromptProvider.allCases.first { $0.activeBundleIdentifiers.contains(bundleIdentifier) }
    }
}
