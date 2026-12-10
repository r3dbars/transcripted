import Foundation

extension Audio {

    // MARK: - Timer Management

    func startTimer() {
        timer?.invalidate()
        diskCheckCounter = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self = self, let start = self.startTime else { return }
            DispatchQueue.main.async {
                self.recordingDuration = Date().timeIntervalSince(start)
            }

            // Live issue #500 attenuation detection. Always drain (even when
            // not recording) so an interval never spans ticks. Forcing
            // sawBuffer false while isMicRecovering resets the streak across
            // deliberate/automatic engine restarts. The cue fires directly
            // on main (this timer runs on the main run loop), matching where
            // stop() fires .recordingStopped.
            let interval = self.drainMicSignalIntervalDiagnostics()
            if self.isRecording,
               self.quietMicAttenuationDetector.consume(
                   rawPeak: interval.rawPeak,
                   processedPeak: interval.processedPeak,
                   appliedGain: interval.minAppliedGain,
                   agcMaxGain: interval.agcMaxGain,
                   sawBuffer: interval.sawBuffer && !self.isMicRecovering
               ) {
                let cueHandler = self.onCaptureLifecycleCue
                cueHandler?(.micAttenuatedByForeignVoiceProcessing)
            }

            // Periodic disk check during recording (~every 30s)
            self.diskCheckCounter += 1
            if self.diskCheckCounter >= 150 {
                self.diskCheckCounter = 0
                self.checkFreeDiskSpaceOffMain()
            }
        }
    }

    /// The volume stat can block on a slow, external or network library, so
    /// it runs on a utility queue; the result comes back to main and only
    /// acts on the recording that asked. Each recording runs one check at a
    /// time: a stat stuck on a hung volume skips that recording's later
    /// checks instead of piling up blocked utility threads, but the next
    /// recording starts with its own slot, and the stuck stat finishing late
    /// never frees a newer recording's slot.
    ///
    /// Returns whether a stat was started. `readFreeSpace` is a test seam
    /// (a fake volume that hangs or reports a number); the app uses the
    /// default.
    @discardableResult
    func checkFreeDiskSpaceOffMain(
        readFreeSpace: @escaping @Sendable (String) -> Int64? = { Audio.freeDiskSpace(atPath: $0) }
    ) -> Bool {
        let generation = recordingSessionGeneration
        guard diskSpaceCheckInFlightGeneration != generation else { return false }
        diskSpaceCheckInFlightGeneration = generation
        let path = paths.audioCaptures.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let freeSpace = readFreeSpace(path)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.diskSpaceCheckInFlightGeneration == generation {
                    self.diskSpaceCheckInFlightGeneration = nil
                }
                guard let freeSpace, self.recordingSessionGeneration == generation, self.isRecording else { return }
                self.reactToFreeDiskSpace(freeSpace)
            }
        }
        return true
    }

    /// Free bytes on the volume holding `path`, or nil if the stat fails.
    static func freeDiskSpace(atPath path: String) -> Int64? {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path)
        return attrs?[FileAttributeKey.systemFreeSize] as? Int64
    }

    /// What the ~30 s disk check does with the free bytes it read on the
    /// recording volume: warn under 100 MB, stop under 50 MB. Split out so a
    /// test can hand it a number instead of needing a nearly full disk.
    func reactToFreeDiskSpace(_ freeSpace: Int64) {
        if freeSpace < 50_000_000 { // 50MB
            AppLogger.audio.error("Disk space critically low during recording, stopping", ["freeSpace": "\(freeSpace / 1_000_000)MB"])
            let generation = self.recordingSessionGeneration
            DispatchQueue.main.async {
                guard self.recordingSessionGeneration == generation, self.isRecording else { return }
                self.error = "Recording stopped — disk space critically low (\(freeSpace / 1_000_000)MB free)"
                self.internalStopCause = .diskLow
                self.stop()
            }
        } else if freeSpace < 100_000_000 { // 100MB
            AppLogger.audio.warning("Disk space low during recording", ["freeSpace": "\(freeSpace / 1_000_000)MB"])
        }
    }

    func stopTimer() {
        timer?.invalidate()
        timer = nil
        recordingDuration = 0.0
    }
}
