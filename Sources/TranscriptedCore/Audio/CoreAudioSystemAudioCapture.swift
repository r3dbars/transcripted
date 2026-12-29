import Foundation
@preconcurrency import AVFoundation
import Synchronization
import CoreAudio
import Combine

/// A private, global process tap. Requires System Audio Recording Only, never
/// enumerates displays/windows and never requests ScreenCaptureKit access.
/// HAL ownership and the non-realtime consumer are confined to `queue`.
public final class CoreAudioSystemAudioCapture: SystemAudioCaptureEngine, @unchecked Sendable {
    /// Package-internal HAL seam: deterministic tests exercise the same queue,
    /// ring, recovery and stop state machine without touching TCC or devices.
    struct HardwareHooks {
        var prepare: () throws -> AVAudioFormat
        var start: () throws -> Void
        var stop: () -> Void
        var currentFormat: () throws -> AVAudioFormat
        var otherAudioIsPlaying: () -> Bool = { false }
    }
    /// Explicit fake registration for tests; ordinary hardware-hook captures
    /// continue to bypass property listeners entirely.
    struct DefaultOutputListenerHooks {
        var add: (DispatchQueue, @escaping AudioObjectPropertyListenerBlock) -> OSStatus
        var remove: (DispatchQueue, @escaping AudioObjectPropertyListenerBlock) -> OSStatus
    }
    public let diagnosticBackendName = "core_audio_tap"
    public let deliversOwnedAudioBuffers = true
    let queue = DispatchQueue(label: "Transcripted.CoreAudioSystemAudioCapture", qos: .userInitiated)
    let listenerQueue = DispatchQueue(label: "Transcripted.CoreAudioSystemAudioCapture.listeners", qos: .userInitiated)
    let queueKey = DispatchSpecificKey<Bool>()
    let errors = CurrentValueSubject<String?, Never>(nil)
    let recovery = PassthroughSubject<SystemAudioRecoveryEvent, Never>()
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var proc: AudioDeviceIOProcID?
    var ring: CoreAudioTapBufferRing?
    /// The recording's format: fixed at the first tap of a recording, since
    /// the host sizes its WAV from it.
    var format: AVAudioFormat?
    /// The live tap's format. Differs from `format` after the output route
    /// changed rate mid-recording; `converter` then resamples back.
    var tapFormat: AVAudioFormat?
    /// The last description the HAL reported and the validated format built
    /// from it. Queue-confined, like the rest of the drain state.
    private var lastReadTapFormat: (description: AudioStreamBasicDescription, format: AVAudioFormat)?
    private var converter: AVAudioConverter?
    var formatReconnects = 0
    static let maxFormatReconnects = 5
    var callback: ((AVAudioPCMBuffer, SystemAudioBufferTiming) -> Void)?
    var timer: DispatchSourceTimer?
    private var drainCadence = CoreAudioTapDrainCadence()
    var running = false
    private var tearingDown = false
    var generation: UInt64 = 0
    private var sourceEpoch: UInt64 = 0
    var recoveryUsed = false
    var recoveryStarted: TimeInterval?
    var sleepPendingSince: TimeInterval?
    /// The tap and aggregate were released for sleep and wait for the wake
    /// reconnect. Nothing stays attached to the output device while asleep.
    var releasedForSleep = false
    /// Checks for a missing wake notice while the tap is released.
    var sleepTimer: DispatchSourceTimer?
    /// The tap can come back attached but delivering digital zeros (seen
    /// after a wake with AirPods as the output). Buffers still arrive, so the
    /// stall check never fires; this watch reconnects instead, and reports
    /// when the tap still hears nothing while another app plays.
    var silenceWatch: SystemAudioSilenceWatch?
    var signalTracker = SystemAudioSignalTracker()
    /// Set once the silence watch gives up on a tap that hears nothing while
    /// another app plays; cleared by real signal or the next start. Read
    /// lock-free from the main thread, which must never wait on this queue.
    let unheardPlayback = Atomic<Bool>(false)
    /// Latched for the recording once signal came back only after a rebuild
    /// or an output move that followed the report, so the tap really had
    /// lost the call. Signal on the same untouched tap means the call was
    /// just quiet (a lobby, nobody talking), a false alarm.
    let playbackLossConfirmed = Atomic<Bool>(false)
    /// Queue-confined. A rebuild or output move happened after the report.
    var tapChangedSinceUnheardReport = false
    /// Block registered for default-output changes while recording.
    var defaultOutputListener: AudioObjectPropertyListenerBlock?
    /// Failed wake/route rebuilds retried since the last delivered buffer.
    var rebuildRetries = 0
    var pendingRebuildRetry: (trigger: RecoveryTrigger, at: TimeInterval)?
    var lastBuffer: TimeInterval = 0
    private var lastFormatCheck: TimeInterval = 0
    /// Host-clock end of the last delivered buffer, when the HAL stamped it.
    /// Measures a reconnect's real hole instead of drain-tick times.
    var lastDeliveredEnd: TimeInterval?
    /// Frame count of the live tap's last popped buffer. A change is a cheap
    /// hint that the route changed rate before the listener or poll noticed.
    private var lastTapBufferFrames: AVAudioFrameCount?
    /// The explained reconnect (wake, route) still waiting for its first
    /// buffer. Its no-show gets its own reconnect instead of spending the
    /// recording's one stall reconnect (deep review M6).
    var awaitingFirstBuffer: RecoveryTrigger?
    /// What the reconnect that never got a buffer was for, so its retry
    /// reports the same kind of interruption.
    var noFirstBufferCause: RecoveryTrigger?
    var overflowReconnects = 0
    static let maxOverflowReconnects = 3
    /// Keeps App Nap from coalescing the drain timer while recording.
    var activity: NSObjectProtocol?
    private var formatListenerInstalled = false
    private var ioContext: UnsafeMutableRawPointer?
    private var listenerContext: UnsafeMutableRawPointer?
    private var lastSuccessRate: Double = 1
    private var continuityFailed = false
    private var producerStoppedSafely = true
    let hardwareHooks: HardwareHooks?
    let defaultOutputListenerHooks: DefaultOutputListenerHooks?
    let clock: () -> TimeInterval
    let macLooksAsleep: () -> Bool
    /// No screen is lit. A failed wake rebuild then waits for the wake
    /// instead of spending retries that would end system audio.
    let screensAreOff: () -> Bool
    /// Off-by-default per-second and route diagnostics (`CaptureTelemetry.swift`).
    let telemetryEnabled: Bool
    var signalTelemetry: CaptureSignalTelemetry?
    var deviceTelemetry: CaptureDeviceTelemetryObserver?
    private var telemetryAggregate: AudioObjectID = 0
    private static let formatListener: AudioObjectPropertyListenerProc = { _, _, _, context in
        if let context {
            Unmanaged<CoreAudioTapBufferRing>.fromOpaque(context).takeUnretainedValue()
                .formatInvalidated.store(true, ordering: .releasing)
        }
        return noErr
    }

    public init() {
        hardwareHooks = nil
        defaultOutputListenerHooks = nil
        clock = { ProcessInfo.processInfo.systemUptime }
        macLooksAsleep = { MacSleepState.looksAsleep() }
        screensAreOff = { MacSleepState.screensAreOff() }
        telemetryEnabled = CaptureTelemetryPreferences.isEnabled()
        queue.setSpecific(key: queueKey, value: true)
    }
    init(hardwareHooks: HardwareHooks, clock: @escaping () -> TimeInterval, telemetryEnabled: Bool = false,
         defaultOutputListenerHooks: DefaultOutputListenerHooks? = nil,
         macLooksAsleep: @escaping () -> Bool = { false },
         screensAreOff: (() -> Bool)? = nil) {
        self.hardwareHooks = hardwareHooks
        self.defaultOutputListenerHooks = defaultOutputListenerHooks
        self.clock = clock
        self.macLooksAsleep = macLooksAsleep
        self.screensAreOff = screensAreOff ?? macLooksAsleep
        self.telemetryEnabled = telemetryEnabled
        queue.setSpecific(key: queueKey, value: true)
    }
    deinit { stopSync() }
    public var audioFormat: AVAudioFormat? { serialized { format } }
    public var errorMessagePublisher: AnyPublisher<String?, Never> { errors.eraseToAnyPublisher() }
    public var recoveryEventPublisher: AnyPublisher<SystemAudioRecoveryEvent, Never> { recovery.eraseToAnyPublisher() }
    public var bufferSuccessRate: Double {
        serialized {
            if continuityFailed { return 0 }
            guard let ring else { return lastSuccessRate }
            let count = ring.received.load(ordering: .relaxed)
            return count == 0 ? 1 : max(0, 1 - Double(ring.dropped.load(ordering: .relaxed)) / Double(count))
        }
    }

    /// The last HAL step that refused, for start-failure and health
    /// diagnostics. A fresh capture object backs each recording attempt, so
    /// this never carries over from an earlier meeting.
    private var lastFailure: SystemAudioTapFailure?
    public var lastHardwareFailure: SystemAudioTapFailure? { serialized { lastFailure } }
    /// Reconnect counts and end reason for this recording. Written and read
    /// only on `queue`, never from the IOProc.
    var tapDiagnostics = SystemAudioTapDiagnostics()
    public var diagnostics: SystemAudioTapDiagnostics { serialized { tapDiagnostics } }

    private func serialized<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return try body() }
        return try queue.sync(execute: body)
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            lastFailure = SystemAudioTapFailure(operation: operation, status: status)
            throw NSError(domain: "CoreAudioSystemAudioCapture", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "System audio \(operation) failed (\(status))."])
        }
    }

    public func prepare() throws {
        try serialized {
            guard device == 0, ring == nil else { return }
            do { try createHardware() } catch { destroyHardware(); throw error }
        }
    }

    private func readTapFormat() throws -> AVAudioFormat {
        if let hardwareHooks { return try hardwareHooks.currentFormat() }
        var asbd = AudioStreamBasicDescription()
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd), "format query")
        // The steady drain polls this every tick. While the HAL reports the
        // same description, reuse the format already built and checked from
        // it instead of allocating an identical AVAudioFormat 20 times a second.
        if let cached = lastReadTapFormat, Self.sameDescription(cached.description, asbd) { return cached.format }
        guard let result = AVAudioFormat(streamDescription: &asbd), result.commonFormat == .pcmFormatFloat32,
              result.channelCount == 2, result.sampleRate.isFinite, result.sampleRate >= 8000,
              result.sampleRate <= 384000 else {
            lastFailure = SystemAudioTapFailure(operation: "unsupported format", status: nil)
            throw NSError(domain: "CoreAudioSystemAudioCapture", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unsupported system audio format."])
        }
        lastReadTapFormat = (asbd, result)
        return result
    }

    static func sameDescription(_ lhs: AudioStreamBasicDescription, _ rhs: AudioStreamBasicDescription) -> Bool {
        lhs.mSampleRate == rhs.mSampleRate && lhs.mFormatID == rhs.mFormatID
            && lhs.mFormatFlags == rhs.mFormatFlags && lhs.mBytesPerPacket == rhs.mBytesPerPacket
            && lhs.mFramesPerPacket == rhs.mFramesPerPacket && lhs.mBytesPerFrame == rhs.mBytesPerFrame
            && lhs.mChannelsPerFrame == rhs.mChannelsPerFrame && lhs.mBitsPerChannel == rhs.mBitsPerChannel
            && lhs.mReserved == rhs.mReserved
    }

    func createHardware() throws {
        sourceEpoch &+= 1
        if let hardwareHooks {
            let current = try hardwareHooks.prepare()
            try acceptFormat(current)
            ring = CoreAudioTapBufferRing(format: current, continuityID: sourceEpoch)
            return
        }
        var pid = getpid()
        var process: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process), "own-process lookup")
        guard process != kAudioObjectUnknown else {
            lastFailure = SystemAudioTapFailure(operation: "own-process exclusion", status: nil)
            throw NSError(domain: "CoreAudioSystemAudioCapture", code: -2, userInfo: [NSLocalizedDescriptionKey: "Could not exclude Transcripted from system audio."])
        }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "tap creation")
        let current = try readTapFormat()
        // The host creates its WAV from the first format. Never silently relabel
        // a changed route's samples with that original format during recovery.
        try acceptFormat(current)
        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Transcripted System Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            // AudioHardware.h: nonzero waits for a tapped application to emit
            // audio. A meeting must start on a quiet Mac without playback.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]
        ]
        try check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &device), "aggregate creation")
        // Pin the aggregate's input clock. Do not rewrite the tap ASBD using a
        // hardware output rate (that would relabel rather than resample PCM).
        var rate = current.sampleRate
        var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectSetPropertyData(device, &rateAddress, 0, nil, UInt32(MemoryLayout<Double>.size), &rate), "aggregate clock setup")
        let ring = CoreAudioTapBufferRing(format: current, continuityID: sourceEpoch)
        self.ring = ring
        var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listenerContext = Unmanaged.passRetained(ring).toOpaque()
        let listenerStatus = AudioObjectAddPropertyListener(tap, &formatAddress, Self.formatListener, listenerContext)
        if listenerStatus != noErr { Unmanaged<CoreAudioTapBufferRing>.fromOpaque(listenerContext).release() }
        try check(listenerStatus, "format listener setup")
        self.listenerContext = listenerContext
        formatListenerInstalled = true
        let ioContext = Unmanaged.passRetained(ring).toOpaque()
        let ioStatus = AudioDeviceCreateIOProcID(device, { _, _, input, inputTime, _, _, context in
            if let context {
                let stamp = inputTime.pointee
                Unmanaged<CoreAudioTapBufferRing>.fromOpaque(context).takeUnretainedValue().push(
                    input,
                    timestamp: stamp
                )
            }
            return noErr
        }, ioContext, &proc)
        if ioStatus != noErr { Unmanaged<CoreAudioTapBufferRing>.fromOpaque(ioContext).release() }
        try check(ioStatus, "callback creation")
        self.ioContext = ioContext
    }

    /// A later tap may run at a different rate (e.g. the output moved to a
    /// Bluetooth headset). Keep the recording's format and resample to it
    /// rather than relabel samples or end system audio for the meeting.
    private func acceptFormat(_ current: AVAudioFormat) throws {
        guard let format, !format.isEqual(current) else {
            if format == nil { format = current }
            tapFormat = current
            converter = nil
            return
        }
        guard let converter = AVAudioConverter(from: current, to: format) else {
            throw NSError(domain: "CoreAudioSystemAudioCapture", code: -3, userInfo: [NSLocalizedDescriptionKey: "System audio format changed. Start a new recording."])
        }
        tapFormat = current
        self.converter = converter
    }

    /// Runs on the consumer queue, never the IOProc thread.
    func convertToRecordingFormat(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter, let format else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, conversionError == nil, output.frameLength > 0 else { return nil }
        return output
    }

    public func start(bufferCallback: @escaping (AVAudioPCMBuffer) -> Void) throws {
        try startTimed { buffer, _ in bufferCallback(buffer) }
    }

    public func startTimed(bufferCallback: @escaping (AVAudioPCMBuffer, SystemAudioBufferTiming) -> Void) throws {
        try serialized {
            guard !tearingDown else {
                throw NSError(domain: "CoreAudioSystemAudioCapture", code: -4, userInfo: [NSLocalizedDescriptionKey: "System audio is stopping."])
            }
            guard !running else { return }
            generation &+= 1
            let startGeneration = generation
            try prepare()
            guard generation == startGeneration else {
                destroyHardware()
                throw NSError(domain: "CoreAudioSystemAudioCapture", code: -4, userInfo: [NSLocalizedDescriptionKey: "System audio start was cancelled."])
            }
            callback = bufferCallback
            tapDiagnostics = SystemAudioTapDiagnostics()
            recoveryUsed = false
            formatReconnects = 0
            overflowReconnects = 0
            awaitingFirstBuffer = nil
            lastDeliveredEnd = nil
            sleepPendingSince = nil
            releasedForSleep = false
            silenceWatch = nil
            signalTracker = SystemAudioSignalTracker()
            unheardPlayback.store(false, ordering: .releasing)
            playbackLossConfirmed.store(false, ordering: .releasing)
            tapChangedSinceUnheardReport = false
            clearRebuildRetryState()
            lastSuccessRate = 1
            continuityFailed = false
            do { try startHardware() } catch { callback = nil; destroyHardware(); throw error }
            silenceWatch = .armed(.start, at: clock())
            installDefaultOutputListener()
            startTelemetry(aggregate: device)
            beginActivity()
            errors.send(nil)
        }
    }

    func startHardware() throws {
        let startGeneration = generation
        if let hardwareHooks { try hardwareHooks.start() }
        else { try check(AudioDeviceStart(device, proc), "start") }
        guard generation == startGeneration else {
            throw NSError(domain: "CoreAudioSystemAudioCapture", code: -4, userInfo: [NSLocalizedDescriptionKey: "System audio start was cancelled."])
        }
        running = true
        lastBuffer = clock()
        lastFormatCheck = lastBuffer
        guard hardwareHooks == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        drainCadence.start(timer)
        timer.setEventHandler { [weak self] in self?.drainAndCheck() }
        self.timer = timer
        timer.resume()
    }

    func drainAndCheck() {
        if releasedForSleep {
            // A retry never runs between a sleep notice and its wake; the
            // wake reconnect covers it.
            if let retry = pendingRebuildRetry, sleepPendingSince == nil, clock() >= retry.at {
                pendingRebuildRetry = nil
                recover(retry.trigger, isRetry: true)
                return
            }
            // `clock` only counts awake time. If no wake notice ever comes,
            // rebuild anyway rather than leave system audio off for the meeting.
            if sleepHoldExpired(at: clock()) { recover(.systemWake) }
            return
        }
        guard running, let ring, let tapFormat else { return }
        let drainGeneration = generation
        let now = clock()
        // The HAL listener invalidates admission without waiting for this
        // consumer queue; polling also catches a missing notification.
        // Checked before overflow: a route change must reconnect, not fail.
        guard !ring.formatInvalidated.load(ordering: .acquiring) else {
            reconnectAfterFormatChange()
            return
        }
        guard !ring.overflowed.load(ordering: .acquiring) else {
            // A buffer shaped for the new route can arrive before the
            // format listener fires. That is a route change, not a hole.
            if let current = try? readTapFormat(), !current.isEqual(tapFormat) {
                reconnectAfterFormatChange()
                return
            }
            // The consumer fell behind (a busy or napping Mac). What was
            // queued before the hole is good audio: keep it, then rebuild.
            // The pad covers the hole (deep review M5).
            //
            // Unless an earlier reconnect is still waiting on its pad: the
            // host holds writes until that pad lands, so this audio would be
            // dropped without being counted. Skip it and let the reconnect
            // below keep the original start, so one pad covers all of it.
            let keepQueued = recoveryStarted == nil
            if keepQueued {
                guard deliverQueued(from: ring, format: tapFormat, at: now, generation: drainGeneration) else { return }
            }
            guard overflowReconnects < Self.maxOverflowReconnects else {
                continuityFailed = true
                fail("System audio failed - capture buffer overflow; audio before the interruption was retained.", reason: "buffer_overflow")
                return
            }
            overflowReconnects += 1
            if keepQueued {
                // Start the interruption where the dropped audio began. The
                // drain clock alone only sees the rebuild, and a long stall
                // is beyond what the host-time check will trust.
                backUpStartOverDroppedAudio(ring, format: tapFormat, now: now)
            }
            AppLogger.audioSystem.warning("System audio fell behind; reconnecting", [
                "attempt": "\(overflowReconnects)"
            ])
            recover(.overflow)
            return
        }
        if now - lastFormatCheck >= CoreAudioTapDrainCadence.formatPollSeconds {
            lastFormatCheck = now
            guard let current = try? readTapFormat(), current.isEqual(tapFormat) else {
                reconnectAfterFormatChange()
                return
            }
        }
        guard deliverQueued(from: ring, format: tapFormat, at: now, generation: drainGeneration) else { return }
        drainCadence.settle(timer, hasDeliveredBuffer: lastTapBufferFrames != nil)
        if signalTelemetry != nil { tickTelemetry(at: now) }
        if let deviceTelemetry, telemetryAggregate != device {
            telemetryAggregate = device
            deviceTelemetry.noteAggregate(device)
        }
        // `clock` is system uptime, which stops while the Mac is asleep, so
        // only awake time counts: a sleep that never reaches a wake cannot
        // switch off stall recovery for the rest of the meeting.
        _ = sleepHoldExpired(at: now)
        // Zero PCM is valid. Absent callbacks recover. A silent wake tap
        // retries the rebuild instead of burning the one stall reconnect.
        if now - lastBuffer > 3, sleepPendingSince == nil {
            switch awaitingFirstBuffer {
            case .systemWake, .silentAfterWake: retryRebuild(awaitingFirstBuffer ?? .systemWake)
            case let waiting? where waiting != .stall && waiting != .noFirstBuffer:
                noFirstBufferCause = waiting; recover(.noFirstBuffer)
            default: recover()
            }
            return
        }
        if silenceWatch == nil, signalTracker.shouldRearm(at: now) {
            silenceWatch = .armed(.lostMidRecording, at: now)
            AppLogger.audioSystem.info("System audio went to digital silence after signal; watching")
        }
        if silenceWatch != nil { checkSilenceWatch(at: now) }
    }

    /// A ring that latched overflow dropped audio no drain saw. Start the
    /// reconnect's interruption where that audio began so the pad covers it,
    /// whichever reconnect runs next. Skipped while an earlier reconnect's
    /// start is still pending, since that start is already earlier.
    func backUpStartOverDroppedAudio(
        _ ring: CoreAudioTapBufferRing,
        format tapFormat: AVAudioFormat,
        now: TimeInterval
    ) {
        guard recoveryStarted == nil, ring.overflowed.load(ordering: .acquiring) else { return }
        let lost = TimeInterval(ring.lostFrames.load(ordering: .relaxed)) / tapFormat.sampleRate
        guard lost > 0 else { return }
        lastBuffer = min(lastBuffer, now - lost)
    }

    /// Delivers what the ring holds. Returns false when the caller must stop:
    /// the format changed (a reconnect already ran) or the host stopped.
    private func deliverQueued(
        from ring: CoreAudioTapBufferRing,
        format tapFormat: AVAudioFormat,
        at now: TimeInterval,
        generation drainGeneration: UInt64
    ) -> Bool {
        // Bound work per tick even if a slow host lets the producer fill again.
        for _ in 0..<ring.capacity {
            // One pool per buffer: this queue never idles during a meeting,
            // so pop, converter and write temporaries would otherwise pile up.
            let step: Bool? = autoreleasepool {
                guard let buffer = ring.pop(format: tapFormat) else { return nil }
                // Publishers below can reenter drain on this same queue and pop
                // another slot. Bind provenance to PCM before any such callback.
                let timestamp = ring.lastPoppedTimestamp
                let continuityID = ring.continuityID
                guard !ring.formatInvalidated.load(ordering: .acquiring) else {
                    reconnectAfterFormatChange()
                    return false
                }
                // A new buffer size mid-stream hints at a rate change the
                // listener missed. Confirm now instead of waiting for the poll,
                // so fewer new-rate samples go out under the old format (M11).
                if let previous = lastTapBufferFrames, previous != buffer.frameLength {
                    lastFormatCheck = now
                    if let current = try? readTapFormat(), !current.isEqual(tapFormat) {
                        reconnectAfterFormatChange()
                        return false
                    }
                }
                lastTapBufferFrames = buffer.frameLength
                let hostStart = Self.hostSeconds(timestamp.mFlags.contains(.hostTimeValid) ? timestamp.mHostTime : 0)
                lastBuffer = now
                rebuildRetries = 0
                awaitingFirstBuffer = nil
                let hasSignal = Self.containsSignal(buffer)
                if hasSignal { signalTracker.noteSignal(at: now) }
                if signalTelemetry != nil { recordTelemetry(buffer, at: now, hostSeconds: hostStart) }
                if silenceWatch != nil { noteSilenceWatchBuffer(hasSignal: hasSignal, at: now) }
                if let started = recoveryStarted {
                    recoveryStarted = nil
                    recovery.send(.gap(duration: Self.interruptionGap(
                        clockGap: max(0, now - started),
                        lastDeliveredEnd: lastDeliveredEnd,
                        firstNewStart: hostStart
                    )))
                    guard generation == drainGeneration else { return false }
                    errors.send(nil)
                    guard generation == drainGeneration else { return false }
                }
                lastDeliveredEnd = hostStart.map { $0 + Double(buffer.frameLength) / tapFormat.sampleRate }
                deliver(buffer, timestamp: timestamp, continuityID: continuityID)
                guard running, generation == drainGeneration else { return false }
                return true
            }
            guard let step else { break }
            guard step else { return false }
        }
        return true
    }

    /// Only a route change counts as a device switch. A wake is the user
    /// sleeping the Mac, and an overflow is this Mac falling behind; both
    /// still hold writes until the pad lands.
    static func recoveryEvent(for trigger: RecoveryTrigger) -> SystemAudioRecoveryEvent {
        switch trigger {
        case .systemWake, .silentAfterWake, .silentWhilePlaying: return .systemWake
        case .overflow: return .fellBehind
        case .stall, .formatChange, .noFirstBuffer: return .deviceSwitch
        }
    }

    static func hostSeconds(_ hostTime: UInt64) -> TimeInterval? {
        hostTime == 0 ? nil : TimeInterval(AudioConvertHostTimeToNanos(hostTime)) / 1_000_000_000
    }

    /// Consumer queue only. Converter output may include earlier input and
    /// priming; its first output frame must not inherit this input's stamp.
    func deliver(_ buffer: AVAudioPCMBuffer, timestamp: AudioTimeStamp, continuityID: UInt64) {
        let direct = converter == nil && format?.isEqual(buffer.format) == true
        guard let output = convertToRecordingFormat(buffer) else { return }
        let timing = direct ? SystemAudioBufferTiming(
            firstSampleHostTime: timestamp.mFlags.contains(.hostTimeValid) ? timestamp.mHostTime : nil,
            sampleTime: timestamp.mFlags.contains(.sampleTimeValid) ? timestamp.mSampleTime : nil,
            sampleRate: buffer.format.sampleRate,
            continuityID: continuityID
        ) : .unavailable
        callback?(output, timing)
    }

    /// The silence a reconnect pads. Drain ticks bracket the hole only to a tick
    /// (~50 ms steady, so a `clockGap` pad can run that short) and miss audio a
    /// rebuild threw away, so host-clock stamps of the last kept and first new
    /// sample win when the HAL gave both and they're plausible (review M8).
    static func interruptionGap(
        clockGap: TimeInterval,
        lastDeliveredEnd: TimeInterval?,
        firstNewStart: TimeInterval?
    ) -> TimeInterval {
        guard let lastDeliveredEnd, let firstNewStart else { return clockGap }
        let measured = firstNewStart - lastDeliveredEnd
        guard measured.isFinite, measured >= 0, measured <= clockGap + 5 else { return clockGap }
        return measured
    }

    static let sleepPendingAwakeLimit: TimeInterval = 30

    static var maxWakeSilenceReconnects: Int { SystemAudioSilenceWatch.maxWakeReconnects }

    static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    enum RecoveryTrigger: String {
        case stall, systemWake, formatChange, silentAfterWake
        /// The tap heard only zeros while another app played, outside a wake.
        case silentWhilePlaying
        /// The consumer fell behind and the ring overflowed.
        case overflow
        /// An explained reconnect that never delivered a buffer.
        case noFirstBuffer
    }

    static let maxRebuildRetries = 4
    func destroyHardware() {
        producerStoppedSafely = true
        let alreadyTearingDown = tearingDown
        tearingDown = true
        defer { tearingDown = alreadyTearingDown }
        timer?.cancel(); timer = nil
        sleepTimer?.cancel(); sleepTimer = nil
        running = false
        if ring != nil { hardwareHooks?.stop() }
        if let proc, device != 0 {
            let stopStatus = AudioDeviceStop(device, proc)
            // If HAL refuses teardown, retain the detached callback context
            // rather than turn an OS teardown failure into use-after-free.
            let status = AudioDeviceDestroyIOProcID(device, proc)
            producerStoppedSafely = stopStatus == noErr && status == noErr
            if status == noErr, let ioContext {
                Unmanaged<CoreAudioTapBufferRing>.fromOpaque(ioContext).release()
            }
        }
        ioContext = nil
        proc = nil
        lastTapBufferFrames = nil
        if formatListenerInstalled, let listenerContext {
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectRemovePropertyListener(tap, &address, Self.formatListener, listenerContext)
            if status == noErr { Unmanaged<CoreAudioTapBufferRing>.fromOpaque(listenerContext).release() }
            formatListenerInstalled = false
        }
        listenerContext = nil
        if let ring {
            let count = ring.received.load(ordering: .relaxed)
            lastSuccessRate = count == 0 ? 1 : max(0, 1 - Double(ring.dropped.load(ordering: .relaxed)) / Double(count))
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        ring = nil
    }

    public func stop() { stopSync() }
    public func finishAndDrain() {
        serialized {
            guard !tearingDown else { return }
            tearingDown = true
            defer { tearingDown = false }
            generation &+= 1
            let finishGeneration = generation
            // Retain the immutable ring/format across producer teardown. No HAL
            // callback can add PCM after successful teardown returns.
            let tail = ring
            let tailFormat = tapFormat
            destroyHardware()
            if let tail, let tailFormat {
                if tail.overflowed.load(ordering: .acquiring) {
                    // What was queued before the hole is good audio, now up
                    // to ~1.4 s of it. Keep it unless the host is still
                    // holding writes for an earlier reconnect's pad.
                    if producerStoppedSafely, recoveryStarted == nil,
                       !tail.formatInvalidated.load(ordering: .acquiring) {
                        for _ in 0..<tail.capacity {
                            guard generation == finishGeneration,
                                  let buffer = tail.pop(format: tailFormat) else { break }
                            deliver(buffer, timestamp: tail.lastPoppedTimestamp, continuityID: tail.continuityID)
                        }
                    }
                    continuityFailed = true
                    errors.send("System audio failed - capture buffer overflow; audio before the interruption was retained.")
                } else if !producerStoppedSafely || tail.formatInvalidated.load(ordering: .acquiring) {
                    continuityFailed = true
                    errors.send("System audio failed - capture could not finalize safely; earlier audio was retained.")
                } else {
                    for _ in 0..<tail.capacity {
                        guard generation == finishGeneration,
                              let buffer = tail.pop(format: tailFormat) else { break }
                        deliver(buffer, timestamp: tail.lastPoppedTimestamp, continuityID: tail.continuityID)
                    }
                    if tail.overflowed.load(ordering: .acquiring) {
                        continuityFailed = true
                        errors.send("System audio failed - could not preserve the final audio buffers.")
                    }
                }
            }
            callback = nil
            format = nil
            tapFormat = nil
            converter = nil
            releasedForSleep = false
            silenceWatch = nil
            removeDefaultOutputListener()
            stopTelemetry()
            clearRebuildRetryState()
            endActivity()
            if recoveryStarted != nil { recoveryStarted = nil; recovery.send(.recoveryAbandoned) }
        }
    }
    public func stopSync() {
        serialized {
            generation &+= 1
            callback = nil
            // Explicit cancellation discards queued PCM. Normal recording
            // completion uses finishAndDrain and its exact-writer handoff.
            destroyHardware()
            format = nil
            tapFormat = nil
            converter = nil
            releasedForSleep = false
            silenceWatch = nil
            removeDefaultOutputListener()
            stopTelemetry()
            clearRebuildRetryState()
            endActivity()
            if recoveryStarted != nil { recoveryStarted = nil; recovery.send(.recoveryAbandoned) }
        }
    }
    static let sleepReleaseWaitSeconds: TimeInterval = 1
    func receiveForTesting(_ buffer: AVAudioPCMBuffer, hostTime: UInt64 = 0) {
        serialized { ring?.push(buffer.audioBufferList, hostTime: hostTime) }
    }
    func receiveForTesting(_ buffer: AVAudioPCMBuffer, timestamp: AudioTimeStamp) {
        serialized { ring?.push(buffer.audioBufferList, timestamp: timestamp) }
    }
    func drainForTesting() { serialized { drainAndCheck() } }
    func defaultOutputChangedForTesting() { serialized { defaultOutputDidChange() } }
    func invalidateFormatForTesting() {
        serialized { ring?.formatInvalidated.store(true, ordering: .releasing) }
    }
}
