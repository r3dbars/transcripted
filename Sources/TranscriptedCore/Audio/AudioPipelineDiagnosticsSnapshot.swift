import CoreAudio
import Foundation
@preconcurrency import AVFoundation

/// Privacy-safe audio pipeline facts used for PostHog and Sentry diagnostics.
/// Never includes device names, UIDs, file paths, app names, transcript text, or raw audio.
struct AudioSignalDiagnosticsSnapshot: Equatable, Sendable {
    let micRawPeak: Float
    let micProcessedPeak: Float
    let systemAudioPeak: Float

    var micRawPeakString: String { Self.peakString(micRawPeak) }
    var micProcessedPeakString: String { Self.peakString(micProcessedPeak) }
    var systemAudioPeakString: String { Self.peakString(systemAudioPeak) }

    private static func peakString(_ value: Float) -> String {
        guard value.isFinite else { return "0.00000" }
        return String(format: "%.5f", max(0, min(1, value)))
    }
}

struct AudioRouteVolumeSnapshot: Equatable, Sendable {
    let defaultInputVolume: String
    let defaultOutputVolume: String
    let defaultSystemOutputVolume: String

    static let unavailable = AudioRouteVolumeSnapshot(
        defaultInputVolume: "unavailable",
        defaultOutputVolume: "unavailable",
        defaultSystemOutputVolume: "unavailable"
    )

    static func captureDefaultRoute() -> AudioRouteVolumeSnapshot {
        let inputDevice = try? AudioObjectID.readDefaultInputDevice()
        let outputDevice = try? AudioObjectID.readDefaultOutputDevice()
        let systemOutputDevice = try? AudioObjectID.readDefaultSystemOutputDevice()

        return AudioRouteVolumeSnapshot(
            defaultInputVolume: volumeString(for: inputDevice, scope: kAudioDevicePropertyScopeInput),
            defaultOutputVolume: volumeString(for: outputDevice, scope: kAudioDevicePropertyScopeOutput),
            defaultSystemOutputVolume: volumeString(for: systemOutputDevice, scope: kAudioDevicePropertyScopeOutput)
        )
    }

    func context(suffix: String) -> [String: String] {
        [
            "default_input_volume_\(suffix)": defaultInputVolume,
            "default_output_volume_\(suffix)": defaultOutputVolume,
            "default_system_output_volume_\(suffix)": defaultSystemOutputVolume,
        ]
    }

    /// Read-only input volume scalar for a specific captured device. Meetings
    /// can capture from a device other than the default input (the input
    /// policy overrides a Bluetooth headset to the built-in mic), so issue #500
    /// scalar-drop detection has to look at the device we actually record from,
    /// not just the system default. Never writes or adjusts volume.
    static func inputVolumeString(for deviceID: AudioDeviceID?) -> String {
        volumeString(for: deviceID, scope: kAudioDevicePropertyScopeInput)
    }

    private static func volumeString(
        for deviceID: AudioDeviceID?,
        scope: AudioObjectPropertyScope
    ) -> String {
        guard let deviceID, deviceID.isValid,
              let value = try? deviceID.readVolumeScalar(scope: scope),
              value.isFinite else {
            return "unavailable"
        }
        return String(format: "%.3f", max(0, min(1, value)))
    }
}

public struct AudioPipelineDiagnosticsSnapshot: Equatable, Sendable {
    public let inputDeviceClass: String
    public let outputDeviceClass: String
    public let systemOutputDeviceClass: String
    public let inputRateHz: String
    public let outputRateHz: String
    public let systemOutputRateHz: String
    public let systemRateHz: String
    public let inputChannels: String
    public let systemChannels: String
    public let systemBackend: String
    public let systemStatus: String
    public let bufferSuccessBucket: String
    public let gapCount: Int
    public let routeChangeCount: Int
    public let recoveryAttemptCount: Int
    public let selectionReason: String
    public let stabilizationAttemptBucket: String
    public let stabilizationOutcome: String
    public let routeStabilityWarning: Bool
    public let micRecovering: Bool
    public let systemFailed: Bool
    public let voiceProcessingRequested: Bool
    public let voiceProcessingActive: Bool
    // Coarse VoiceProcessingStartFallbackState rawValue ("none"/"attempted"):
    // whether this recording session engaged the bounded start-time retry
    // without Apple voice processing after VPIO failed to activate.
    public let voiceProcessingStartFallback: String
    public let softwareAGCRequested: Bool
    public let realtimeAGCActive: Bool
    public let micRawPeak: String
    public let micProcessedPeak: String
    public let systemAudioPeak: String
    public let defaultInputVolumeBefore: String
    public let defaultOutputVolumeBefore: String
    public let defaultSystemOutputVolumeBefore: String
    public let defaultInputVolumeDuring: String
    public let defaultOutputVolumeDuring: String
    public let defaultSystemOutputVolumeDuring: String
    public let capturedInputVolumeBefore: String
    // Input volume scalar read from the device meetings actually capture from
    // (which can differ from the default input device). Lets issue #500
    // scalar-drop detection stay correct when the meeting input policy
    // overrides a Bluetooth headset to the built-in mic.
    public let capturedInputVolumeDuring: String
    // The last Core Audio tap step that refused and its OSStatus code
    // (`SystemAudioTapFailure`). "none" when nothing failed or the backend
    // is not the process tap. Defaulted so existing fixtures keep compiling.
    public var systemTapFailedStep: String = "none"
    public var systemTapFailedStatus: String = "none"
    // What the tap did to keep call audio alive this recording. Raw counts
    // here; the app buckets them before anything leaves the device.
    public var systemTap: SystemAudioTapDiagnostics = .empty
    // Mic graph rebuilds because the input format moved (AirPods call
    // profile), start and recovery combined.
    public var micFormatRebuildCount: Int = 0
    // Code of the mic write failure that hit the consecutive-write cap
    // (`MicWriteFailureStatus`, e.g. `posix_5`, "none" when no streak did) and
    // how many times the write path reopened the mic on a new segment this
    // recording (`MicWriteFailureCapPolicy`). Defaulted so existing fixtures
    // keep compiling.
    public var micWriteStatus: String = MicWriteFailureStatus.none
    public var micWriteReopenCount: Int = 0
    /// Which recorder captures the meeting mic: `pinnedMicBackend` while
    /// `PinnedMicrophoneCapture` owns it, `engineMicBackend` otherwise. Always
    /// one of those two strings. Defaulted so existing fixtures keep compiling.
    public var micBackend: String = AudioPipelineDiagnosticsSnapshot.engineMicBackend
    /// The pinned recorder's own health counts. Nil on the `AVAudioEngine`
    /// path. Plain counters: no device identity rides along.
    public var pinnedMicrophoneDiagnostics: PinnedMicrophoneCaptureDiagnostics? = nil

    public static let pinnedMicBackend = PinnedMicrophoneCapture.diagnosticBackendName
    public static let engineMicBackend = "av_audio_engine"

    public var privacySafeContext: [String: String] {
        var context: [String: String] = [
            "buffer_success_bucket": bufferSuccessBucket,
            "captured_input_volume_before": capturedInputVolumeBefore,
            "captured_input_volume_during": capturedInputVolumeDuring,
            "default_input_volume_before": defaultInputVolumeBefore,
            "default_input_volume_during": defaultInputVolumeDuring,
            "default_output_volume_before": defaultOutputVolumeBefore,
            "default_output_volume_during": defaultOutputVolumeDuring,
            "default_system_output_volume_before": defaultSystemOutputVolumeBefore,
            "default_system_output_volume_during": defaultSystemOutputVolumeDuring,
            "gap_count": "\(gapCount)",
            "input_channels": inputChannels,
            "input_device_class": inputDeviceClass,
            "input_rate_hz": inputRateHz,
            "mic_processing": micProcessingLabel,
            "mic_processed_peak": micProcessedPeak,
            "mic_raw_peak": micRawPeak,
            "mic_format_rebuilds": "\(micFormatRebuildCount)",
            "mic_write_reopens": "\(micWriteReopenCount)",
            "mic_write_status": micWriteStatus,
            "mic_recovering": boolString(micRecovering),
            "output_device_class": outputDeviceClass,
            "output_rate_hz": outputRateHz,
            "realtime_agc": boolString(realtimeAGCActive),
            "recovery_attempt_count": "\(recoveryAttemptCount)",
            "route_change_count": "\(routeChangeCount)",
            "selection_reason": selectionReason,
            "stabilization_attempt_bucket": stabilizationAttemptBucket,
            "stabilization_outcome": stabilizationOutcome,
            "route_stability_warning": boolString(routeStabilityWarning),
            "system_backend": systemBackend,
            "system_channels": systemChannels,
            "system_peak": systemAudioPeak,
            "system_failed": boolString(systemFailed),
            "system_output_device_class": systemOutputDeviceClass,
            "system_output_rate_hz": systemOutputRateHz,
            "system_rate_hz": systemRateHz,
            "system_status": systemStatus,
            "system_tap_status": systemTapFailedStatus,
            "system_tap_step": systemTapFailedStep,
            "system_end_reason": systemTap.endReason,
            "system_format_reconnects": "\(systemTap.formatReconnects)",
            "system_rebuild_retries": "\(systemTap.rebuildRetries)",
            "system_silent_reconnects": "\(systemTap.silentReconnects)",
            "system_silent_unresolved": boolString(systemTap.silentUnresolved),
            "system_sleep_count": "\(systemTap.sleeps)",
            "system_stall_reconnects": "\(systemTap.stallReconnects)",
            "system_wake_reconnects": "\(systemTap.wakeReconnects)",
            "voice_processing": boolString(voiceProcessingRequested),
            "voice_processing_active": boolString(voiceProcessingActive),
            "voice_processing_start_fallback": voiceProcessingStartFallback,
            "mic_backend": micBackend,
        ]
        if let pinned = pinnedMicrophoneDiagnostics {
            // Raw counts are for local diagnostics, like `gap_count` above;
            // no off-device allowlist names them. The `_bucket` keys are the
            // ones PostHog, Sentry tags, and support packets allow.
            // Clamped so `Int(_:)` can never trap on a nonsense total.
            let paddedSeconds = pinned.paddedSeconds.isFinite ? min(max(0, pinned.paddedSeconds), 1_000_000) : 0
            context["pinned_mic_restart_count"] = "\(max(0, pinned.restarts))"
            context["pinned_mic_gap_count"] = "\(max(0, pinned.gaps))"
            context["pinned_mic_padded_seconds"] = "\(Int(paddedSeconds.rounded()))"
            context["pinned_mic_dropped_callback_count"] = "\(max(0, pinned.droppedCallbacks))"
            context["pinned_mic_restart_bucket"] = Self.countBucket(pinned.restarts)
            context["pinned_mic_gap_bucket"] = Self.countBucket(pinned.gaps)
            context["pinned_mic_padded_bucket"] = Self.paddedSecondsBucket(paddedSeconds)
            context["pinned_mic_dropped_callback_bucket"] = Self.countBucket(pinned.droppedCallbacks)
        }
        return context
    }

    /// Same edges as the app's `AnalyticsReporter.countBucket`, which Core
    /// cannot import.
    static func countBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1: return "1"
        case 2...3: return "2_3"
        case 4...9: return "4_9"
        default: return "10_plus"
        }
    }

    /// Total silence the pinned recorder padded in. Sub-second edges matter:
    /// a healthy recording pads nothing or a few short blips.
    static func paddedSecondsBucket(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0" }
        switch seconds {
        case ..<1: return "lt_1s"
        case ..<10: return "1_9s"
        case ..<60: return "10_59s"
        default: return "60s_plus"
        }
    }

    private func boolString(_ value: Bool) -> String {
        value ? "true" : "false"
    }

    private var micProcessingLabel: String {
        if voiceProcessingRequested {
            return "apple_voice_processing"
        }
        if softwareAGCRequested {
            return "software_agc"
        }
        return "none"
    }
}

extension Audio {
    public func createPipelineDiagnosticsSnapshot(
        overrideSystemAudioStatus: SystemAudioStatus? = nil
    ) -> AudioPipelineDiagnosticsSnapshot {
        let inputDevice = try? AudioObjectID.readDefaultInputDevice()
        let outputDevice = try? AudioObjectID.readDefaultOutputDevice()
        let systemOutputDevice = try? AudioObjectID.readDefaultSystemOutputDevice()
        // Main-thread callers (route-stability warning, analytics) must not
        // wait on the graph lock: device recovery holds it across a whole
        // graph rebuild, including voice-processing arming and HAL reads that
        // can stall for seconds. When it's busy, report the graph fields as
        // unknown instead of hanging the UI.
        let graphState = graphStateForDiagnostics()
        let currentCapturedInputDevice = graphState?.inputDeviceID
        let actualInputDevice = currentCapturedInputDevice ?? inputDevice
        let inputFormat = graphState?.inputFormat
        // A mic-only recording has no tap. Don't report the previous
        // meeting's backend, format, or buffer health as this one's.
        let recordingSystemCapture = recordingSystemAudioCapture
        let systemFormat = recordingSystemCapture?.audioFormat
        let signalSnapshot = signalDiagnosticsSnapshot
        let routeVolumeBefore = recordingStartRouteVolumeSnapshot ?? .unavailable
        let routeVolumeDuring = AudioRouteVolumeSnapshot.captureDefaultRoute()
        let tapCapture = recordingSystemCapture as? CoreAudioSystemAudioCapture
        let tapFailure = tapCapture?.lastHardwareFailure ?? .none
        let tapDiagnostics = tapCapture?.diagnostics ?? .empty
        let micWriteHealth = micWriteFailureHealthSnapshot
        // Take the reference under the graph lock, then read the counters
        // (a hop onto the capture's own queue) after releasing it.
        let pinnedCapture = graphState?.pinnedCapture
        let pinnedDiagnostics = pinnedCapture?.diagnostics
        // The lock-free mirror keeps the backend label right while the graph
        // lock is busy.
        let recordsThroughPinnedMicrophone = graphState.map { $0.pinnedCapture != nil }
            ?? isRecordingThroughPinnedMicrophone

        return AudioPipelineDiagnosticsSnapshot(
            inputDeviceClass: Self.deviceClass(for: actualInputDevice),
            outputDeviceClass: Self.deviceClass(for: outputDevice),
            systemOutputDeviceClass: Self.deviceClass(for: systemOutputDevice),
            inputRateHz: Self.rateString(inputFormat?.sampleRate ?? Self.nominalRate(for: actualInputDevice)),
            outputRateHz: Self.rateString(Self.nominalRate(for: outputDevice)),
            systemOutputRateHz: Self.rateString(Self.nominalRate(for: systemOutputDevice)),
            systemRateHz: Self.rateString(systemFormat?.sampleRate),
            inputChannels: Self.channelString(inputFormat?.channelCount),
            systemChannels: Self.channelString(systemFormat?.channelCount),
            systemBackend: recordingSystemCapture?.diagnosticBackendName ?? "none",
            systemStatus: Self.statusName(overrideSystemAudioStatus ?? systemAudioStatus),
            bufferSuccessBucket: Self.successRateBucket(recordingSystemCapture?.bufferSuccessRate),
            gapCount: recordingGaps.count,
            routeChangeCount: deviceSwitchCount,
            recoveryAttemptCount: recoveryAttemptCount,
            selectionReason: meetingInputSelectionReasonValue,
            stabilizationAttemptBucket: meetingRouteStabilizationAttemptBucket,
            stabilizationOutcome: meetingRouteStabilizationOutcomeValue,
            routeStabilityWarning: meetingRouteStabilityWarningEmitted,
            micRecovering: isMicRecovering,
            systemFailed: systemAudioFailed,
            voiceProcessingRequested: enableVoiceProcessing,
            voiceProcessingActive: voiceProcessingEnabled,
            voiceProcessingStartFallback: voiceProcessingStartFallbackValue,
            softwareAGCRequested: enableSoftwareAGC,
            realtimeAGCActive: realtimeAGC != nil,
            micRawPeak: signalSnapshot.micRawPeakString,
            micProcessedPeak: signalSnapshot.micProcessedPeakString,
            systemAudioPeak: signalSnapshot.systemAudioPeakString,
            defaultInputVolumeBefore: routeVolumeBefore.defaultInputVolume,
            defaultOutputVolumeBefore: routeVolumeBefore.defaultOutputVolume,
            defaultSystemOutputVolumeBefore: routeVolumeBefore.defaultSystemOutputVolume,
            defaultInputVolumeDuring: routeVolumeDuring.defaultInputVolume,
            defaultOutputVolumeDuring: routeVolumeDuring.defaultOutputVolume,
            defaultSystemOutputVolumeDuring: routeVolumeDuring.defaultSystemOutputVolume,
            capturedInputVolumeBefore: recordingStartCapturedInputVolume(matching: currentCapturedInputDevice),
            capturedInputVolumeDuring: AudioRouteVolumeSnapshot.inputVolumeString(for: currentCapturedInputDevice),
            systemTapFailedStep: tapFailure.step,
            systemTapFailedStatus: tapFailure.status,
            systemTap: tapDiagnostics,
            micFormatRebuildCount: micFormatRebuildCount,
            micWriteStatus: micWriteHealth.capStatus,
            micWriteReopenCount: micWriteHealth.segmentReopens,
            micBackend: recordsThroughPinnedMicrophone
                ? AudioPipelineDiagnosticsSnapshot.pinnedMicBackend
                : AudioPipelineDiagnosticsSnapshot.engineMicBackend,
            pinnedMicrophoneDiagnostics: pinnedDiagnostics
        )
    }

    public func createRouteVolumeDiagnosticsContext(currentPhase: String) -> [String: String] {
        let before = recordingStartRouteVolumeSnapshot ?? .unavailable
        let current = AudioRouteVolumeSnapshot.captureDefaultRoute()
        return before.context(suffix: "before").merging(
            current.context(suffix: currentPhase),
            uniquingKeysWith: { _, new in new }
        )
    }

    struct DiagnosticsGraphState {
        var inputDeviceID: AudioDeviceID?
        var inputFormat: AudioRecordingFormatSnapshot?
        var pinnedCapture: PinnedMicrophoneCapture?
    }

    /// One non-blocking read of the graph fields the snapshot needs. Nil when
    /// another thread holds the graph lock.
    func graphStateForDiagnostics() -> DiagnosticsGraphState? {
        withAudioGraphLockIfAvailable {
            var state = DiagnosticsGraphState(pinnedCapture: pinnedMicrophoneCapture)
            if let inputNode {
                let deviceID = inputNode.auAudioUnit.deviceID
                state.inputDeviceID = deviceID.isValid ? deviceID : nil
                state.inputFormat = AudioRecordingFormatPolicy.snapshot(recordingFormat(for: inputNode))
            }
            return state
        }
    }

    private static func nominalRate(for deviceID: AudioDeviceID?) -> Double? {
        guard let deviceID, deviceID.isValid else { return nil }
        return try? deviceID.readNominalSampleRate()
    }

    private static func deviceClass(for deviceID: AudioDeviceID?) -> String {
        guard let deviceID, deviceID.isValid else { return "unknown" }
        let transport = (try? deviceID.readTransportType()) ?? UInt32(kAudioDeviceTransportTypeUnknown)

        switch transport {
        case UInt32(kAudioDeviceTransportTypeBuiltIn):
            return "built_in"
        case UInt32(kAudioDeviceTransportTypeBluetooth),
             UInt32(kAudioDeviceTransportTypeBluetoothLE):
            return "bluetooth"
        case UInt32(kAudioDeviceTransportTypeUSB):
            return "usb"
        case UInt32(kAudioDeviceTransportTypeHDMI):
            return "hdmi"
        case UInt32(kAudioDeviceTransportTypeDisplayPort):
            return "display_port"
        case UInt32(kAudioDeviceTransportTypeAirPlay):
            return "airplay"
        case UInt32(kAudioDeviceTransportTypeAggregate),
             UInt32(kAudioDeviceTransportTypeAutoAggregate):
            return "aggregate"
        case UInt32(kAudioDeviceTransportTypeVirtual):
            return "virtual"
        case UInt32(kAudioDeviceTransportTypePCI):
            return "pci"
        case UInt32(kAudioDeviceTransportTypeFireWire):
            return "firewire"
        case UInt32(kAudioDeviceTransportTypeThunderbolt):
            return "thunderbolt"
        case UInt32(kAudioDeviceTransportTypeAVB):
            return "avb"
        default:
            return "other"
        }
    }

    private static func rateString(_ rate: Double?) -> String {
        guard let rate, rate.isFinite, rate > 0 else { return "unknown" }
        return "\(Int(rate.rounded()))"
    }

    private static func channelString(_ count: AVAudioChannelCount?) -> String {
        guard let count, count > 0 else { return "unknown" }
        return "\(count)"
    }

    private static func successRateBucket(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else { return "unknown" }
        switch rate {
        case 0.98...:
            return "98_100"
        case 0.90..<0.98:
            return "90_97"
        case 0.80..<0.90:
            return "80_89"
        case 0.50..<0.80:
            return "50_79"
        default:
            return "lt_50"
        }
    }

    private static func statusName(_ status: SystemAudioStatus) -> String {
        switch status {
        case .unknown:
            return "unknown"
        case .healthy:
            return "healthy"
        case .reconnecting:
            return "reconnecting"
        case .silent:
            return "silent"
        case .failed:
            return "failed"
        }
    }
}
