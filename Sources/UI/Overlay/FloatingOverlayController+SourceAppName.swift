// FloatingOverlayController+SourceAppName.swift
// Resolves the target app's display name off the main actor when a dictation
// panel shows so `pushStateToIsland()` never triggers a synchronous
// LaunchServices `localizedName` lookup during dictation start or state changes.

import AppKit

extension FloatingOverlayController {
    func setIslandSourceApp(_ sourceApp: NSRunningApplication?) {
        islandSourceAppNameTask?.cancel()
        islandSourceAppNameTask = nil
        let token = islandSourceAppNameEpoch.begin()

        let previousPID = islandSourceApp?.processIdentifier
        islandSourceApp = sourceApp

        guard let sourceApp else {
            islandSourceAppName = nil
            return
        }

        let targetPID = sourceApp.processIdentifier
        if previousPID != targetPID {
            islandSourceAppName = nil
        }
        guard islandSourceAppName == nil, targetPID > 0 else { return }

        islandSourceAppNameTask = Task { @MainActor [weak self] in
            let resolved = await RunningApplicationsReader.localizedName(forProcessID: targetPID)
            guard !Task.isCancelled, let self,
                  self.islandSourceAppNameEpoch.finishIfCurrent(token),
                  self.isVisible else {
                return
            }
            self.islandSourceAppNameTask = nil
            guard self.islandSourceAppName != resolved else { return }
            self.islandSourceAppName = resolved
            self.pushStateToIsland()
        }
    }

    /// A take that starts while the island is still up (the last take's
    /// Pasted beat) points the island at its own app. The display stays.
    func retargetIslandSourceApp(_ sourceApp: NSRunningApplication?) {
        guard let sourceApp, sourceApp.processIdentifier != islandSourceApp?.processIdentifier else { return }
        setIslandSourceApp(sourceApp)
        pushStateToIsland()
    }
}
