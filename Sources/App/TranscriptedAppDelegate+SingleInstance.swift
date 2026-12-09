// TranscriptedAppDelegate+SingleInstance.swift
// A second launch asks this instance to come forward; this answers it.

import AppKit

extension TranscriptedAppDelegate {
    func installSingleInstanceReopenHandler() {
        guard singleInstanceReopenObserver == nil else { return }

        singleInstanceReopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: SingleInstanceGuard.reopenNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSingleInstanceReopenRequest()
            }
        }
    }

    func handleSingleInstanceReopenRequest() {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)

        // Reopening must not start an app-modal event loop (see
        // SingleInstanceReopenPolicy); the instance lock still keeps the newly
        // launched copy from touching shared recording state.
        let button = statusItem?.button
        switch SingleInstanceReopenPolicy.surface(
            onboardingComplete: PermissionsOnboardingPreferences.hasCompleted(),
            hasStatusItem: button != nil && popover != nil
        ) {
        case .onboarding:
            onboardingWindowController.present(entrypoint: "single_instance_reopen")
        case .popover:
            if let button, let popover {
                showMainPopover(relativeTo: button, popover: popover, entrypoint: "single_instance_reopen")
            }
        case .settingsFallback:
            showSettingsWindow(page: .home, source: "single_instance_reopen")
        }
    }
}
