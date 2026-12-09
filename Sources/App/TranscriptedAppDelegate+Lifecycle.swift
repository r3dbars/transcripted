// TranscriptedAppDelegate+Lifecycle.swift
// Login-item launch detection and the Quit confirmation dialogs

import SwiftUI
import AppKit
import AVFoundation
import Carbon
import Combine
import Darwin
import TranscriptedCore
import UniformTypeIdentifiers

extension TranscriptedAppDelegate {
    var onboardingWindowController: TranscriptedOnboardingWindowController {
        if let existing = onboardingWindowControllerStorage {
            return existing
        }
        let controller = TranscriptedOnboardingWindowController(
            makeView: { [unowned self] in self.makeOnboardingView() },
            onPresent: { [weak self] entrypoint in
                self?.trackOnboardingShown(entrypoint: entrypoint)
            },
            onDidClose: { [weak self] in
                self?.onboardingWindowControllerStorage = nil
            }
        )
        onboardingWindowControllerStorage = controller
        return controller
    }

    var isOnboardingWindowVisible: Bool {
        onboardingWindowControllerStorage?.isVisible == true
    }

    /// Runs before any window exists, so the registered default is in place for the first drag.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Private AppKit key (not public API). With `.fullSizeContentView` and a
        // transparent titlebar, dragging a window onto another display makes AppKit
        // snap it mid-drag to the frame it last had on that display, so it jumps away
        // from the pointer. NO turns that snap off. `register(defaults:)` only holds
        // the value in memory; nothing is written to the user's preferences.
        UserDefaults.standard.register(defaults: ["NSScreenLayoutAdjustOnWindowMove": false])
        // With Show in Dock off, go accessory now rather than at the end of
        // launch, so the Dock tile doesn't flash up and vanish at every login.
        // `ActivationPolicyController` takes over in didFinishLaunching.
        let launchPolicy = ActivationPolicyDecision.desiredPolicy(
            showInDock: DockVisibilityPreferences.isVisible(),
            isMeetingRecording: false,
            isDictationRecording: false
        )
        if launchPolicy == .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// macOS tags a login-item start on the open-application event.
    static func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }

    /// `secondsSinceConsoleLogin()`, also telling launch telemetry whether
    /// this counts as a login start (same 120 s window as the Home window).
    static func secondsSinceConsoleLoginNotingLaunch(launchedAsLoginItem: Bool) -> TimeInterval? {
        if launchedAsLoginItem {
            LaunchTimingTelemetry.noteLaunchedAtLogin(true)
            return nil
        }
        let secondsSinceLogin = secondsSinceConsoleLogin()
        LaunchTimingTelemetry.noteLaunchedAtLogin(
            secondsSinceLogin.map { $0 < LaunchWindowPolicy.loginStartWindowSeconds } ?? false
        )
        return secondsSinceLogin
    }

    /// How long ago this user's current console login happened, from utmpx.
    static func secondsSinceConsoleLogin(now: Date = Date()) -> TimeInterval? {
        let user = NSUserName()
        var latestLogin: Date?
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            guard Int(entry.pointee.ut_type) == Int(USER_PROCESS) else { continue }
            let line = withUnsafeBytes(of: entry.pointee.ut_line) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard line == "console" else { continue }
            let entryUser = withUnsafeBytes(of: entry.pointee.ut_user) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard entryUser == user else { continue }
            let loginTime = Date(timeIntervalSince1970: TimeInterval(entry.pointee.ut_tv.tv_sec))
            if latestLogin.map({ loginTime > $0 }) ?? true {
                latestLogin = loginTime
            }
        }
        return latestLogin.map { now.timeIntervalSince($0) }
    }
    func replyToPendingTerminationRequests(_ sender: NSApplication, shouldTerminate: Bool) {
        let replyCount = max(pendingTerminationReplyCount, 1)
        pendingTerminationReplyCount = 0

        for _ in 0..<replyCount {
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    }

    func activeMeetingTerminationDecision() -> ActiveMeetingQuitDecision {
        guard #available(macOS 14.0, *) else { return .saveAudioAndQuit }
        let activeCapture = appState.meetingSession.shouldConfirmQuitForActiveCapture
        let backgroundWork = appState.meetingSession.shouldConfirmQuitForBackgroundTranscription
        guard ActiveMeetingQuitConfirmationPolicy.shouldConfirmQuit(
            activeMeetingCapture: activeCapture,
            backgroundTranscriptionWork: backgroundWork
        ) else {
            return .saveAudioAndQuit
        }

        // Once Stop has been pressed the audio is only being saved: "still
        // recording", Keep Recording, and Stop Recording would all be wrong,
        // so that phase gets the Keep Open / Save Audio & Quit dialog.
        let isSavingAfterStop: Bool
        if case .stoppingRecording = appState.meetingSession.state {
            isSavingAfterStop = true
        } else {
            isSavingAfterStop = false
        }
        guard activeCapture, !isSavingAfterStop else {
            return confirmQuitDuringBackgroundMeetingWork()
        }

        return confirmQuitDuringActiveMeeting()
    }

    private func confirmQuitDuringActiveMeeting() -> ActiveMeetingQuitDecision {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)

        let presentation = ActiveMeetingQuitConfirmationPolicy.presentation
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = presentation.title
        alert.informativeText = presentation.message
        alert.addButton(withTitle: presentation.keepRecordingTitle)
        alert.addButton(withTitle: presentation.stopAndTranscribeTitle)
        alert.addButton(withTitle: presentation.saveAudioAndQuitTitle)
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.last?.keyEquivalent = ""

        switch runQuitAlertMappingEscapeToFirstButton(alert) {
        case .alertSecondButtonReturn:
            return .stopAndTranscribe
        case .alertThirdButtonReturn:
            return .saveAudioAndQuit
        default:
            return .keepRecording
        }
    }

    private func confirmQuitDuringBackgroundMeetingWork() -> ActiveMeetingQuitDecision {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)

        let presentation = ActiveMeetingQuitConfirmationPolicy.backgroundPresentation
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = presentation.title
        alert.informativeText = presentation.message
        alert.addButton(withTitle: presentation.keepOpenTitle)
        alert.addButton(withTitle: presentation.saveAudioAndQuitTitle)
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.last?.keyEquivalent = ""

        switch runQuitAlertMappingEscapeToFirstButton(alert) {
        case .alertSecondButtonReturn:
            return .saveAudioAndQuit
        default:
            return .keepRecording
        }
    }

    /// Writing's last entry couldn't be saved. Keep Open is the safe default.
    func confirmQuitWithUnsavedWriting() -> Bool {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Your latest writing isn't saved"
        alert.informativeText = "Transcripted couldn't save what you typed in the last few minutes. "
            + "Check that your capture library's drive is connected, then try again. "
            + "If you quit now, that writing is lost."
        alert.addButton(withTitle: "Keep Open")
        alert.addButton(withTitle: "Quit Anyway")
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.last?.keyEquivalent = ""
        return runQuitAlertMappingEscapeToFirstButton(alert) == .alertSecondButtonReturn
    }

    /// NSAlert only maps Esc to a button titled "Cancel", so Esc in the quit
    /// dialogs did nothing. Map it to the first button (Keep Recording / Keep
    /// Open), the same safe choice Return picks.
    private func runQuitAlertMappingEscapeToFirstButton(_ alert: NSAlert) -> NSApplication.ModalResponse {
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, event.window === alert.window else { return event }
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return nil
        }
        defer {
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
            }
        }
        return alert.runModal()
    }
}
