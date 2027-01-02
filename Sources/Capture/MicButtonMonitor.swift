// MicButtonMonitor.swift
// Listens to one device's button and reports finished tap groups. Everything
// runs on its own queue, so counting never waits for the main thread. It opens
// no audio device and no engine: which mic records is a separate setting.

import Foundation
import IOKit
import IOKit.hid

final class MicButtonMonitor: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case off
        /// Listening for the device to be connected.
        case waiting
        case live
        /// macOS hasn't allowed Input Monitoring.
        case needsAccess
        /// Another app holds the button.
        case busy
    }

    private static let retrySeconds: TimeInterval = 3
    /// Lets an event already on its way arrive before the group is closed.
    private static let timerSlack: TimeInterval = 0.02

    private let queue = DispatchQueue(label: "com.transcripted.mic-button", qos: .userInteractive)
    private let onGroupStart: @Sendable (_ at: TimeInterval) -> Void
    private let onTaps: @Sendable (MicButtonTaps, _ at: TimeInterval) -> Void
    private let onState: @Sendable (State) -> Void

    // Only touched on `queue`.
    private var manager: IOHIDManager?
    private var openChoice: MicButtonChoice?
    private var devices: [UInt: IOHIDDevice] = [:]
    private final class Discovery {
        let monitor: MicButtonMonitor
        init(_ monitor: MicButtonMonitor) { self.monitor = monitor }
    }
    private var discovery: Discovery?
    /// The last one pressed. Taps on two mics never add up.
    private var tappedDevice: UInt?
    private var edges = MicButtonEdges()
    private var counter = MicButtonTapCounter(mostTaps: .single)
    /// Bumped by every start and stop, so a late retry can't bring back an old one.
    private var generation = 0
    private var timerGeneration = 0
    private var state = State.off {
        didSet { if state != oldValue { onState(state) } }
    }

    init(
        onGroupStart: @escaping @Sendable (_ at: TimeInterval) -> Void,
        onTaps: @escaping @Sendable (MicButtonTaps, _ at: TimeInterval) -> Void,
        onState: @escaping @Sendable (State) -> Void
    ) {
        self.onGroupStart = onGroupStart
        self.onTaps = onTaps
        self.onState = onState
    }

    func start(_ choice: MicButtonChoice, mostTaps: MicButtonTaps) {
        queue.async { [self] in
            counter = MicButtonTapCounter(mostTaps: mostTaps)
            close()
            open(choice)
        }
    }

    func setMostTaps(_ mostTaps: MicButtonTaps) {
        queue.async { [self] in
            guard mostTaps != counter.mostTaps else { return }
            counter = MicButtonTapCounter(mostTaps: mostTaps)
            resetTaps()
        }
    }

    func stop() {
        queue.async { [self] in
            close()
            state = .off
        }
    }

    // MARK: - On the queue

    private func open(_ choice: MicButtonChoice) {
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
            state = .needsAccess
            retry(choice)
            return
        }
        // Discovery must never seize a matching device before inspecting it.
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        IOHIDManagerSetDeviceMatching(manager, MicButtonHID.matching(choice) as CFDictionary)
        let token = Discovery(self)
        discovery = token
        let context = Unmanaged.passUnretained(token).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard let context, result == kIOReturnSuccess else { return }
            let token = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
            guard token === token.monitor.discovery else { return }
            token.monitor.connected(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let token = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
            guard token === token.monitor.discovery else { return }
            token.monitor.disconnected(device)
        }, context)
        IOHIDManagerSetDispatchQueue(manager, queue)
        IOHIDManagerSetCancelHandler(manager) { withExtendedLifetime((token, manager)) {} }
        self.manager = manager
        openChoice = choice
        state = .waiting
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerActivate(manager)
        if result != kIOReturnSuccess {
            giveUpForNow(choice, state: result == kIOReturnNotPermitted ? .needsAccess : .busy)
        }
    }

    private func giveUpForNow(_ choice: MicButtonChoice, state: State) {
        close()
        self.state = state
        retry(choice)
    }

    private func close() {
        generation += 1
        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerCancel(manager)
        }
        manager = nil
        openChoice = nil
        discovery = nil
        for device in devices.values { releaseDevice(device) }
        devices.removeAll()
        resetTaps()
    }

    private func retry(_ choice: MicButtonChoice) {
        let expected = generation
        queue.asyncAfter(deadline: .now() + Self.retrySeconds) { [weak self] in
            guard let self, self.generation == expected else { return }
            self.open(choice)
        }
    }

    private func resetTaps() {
        timerGeneration += 1
        edges = MicButtonEdges()
        counter = MicButtonTapCounter(mostTaps: counter.mostTaps)
    }

    private func connected(_ device: IOHIDDevice) {
        guard let choice = openChoice, devices[Self.key(device)] == nil else { return }
        let info = MicButtonHID.interface(of: device)
        guard MicButtonHID.canOpen(info, for: choice, inventory: MicButtonHID.connectedInterfaces()) else { return }
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        guard result == kIOReturnSuccess else {
            giveUpForNow(choice, state: result == kIOReturnNotPermitted ? .needsAccess : .busy)
            return
        }
        IOHIDDeviceSetInputValueMatchingMultiple(device, MicButtonHID.buttonUsages.map {
            [kIOHIDElementUsagePageKey: MicButtonHID.consumerPage, kIOHIDElementUsageKey: Int($0)]
        } as CFArray)
        IOHIDDeviceRegisterInputValueCallback(device, { context, result, _, value in
            guard let context, result == kIOReturnSuccess else { return }
            Unmanaged<MicButtonMonitor>.fromOpaque(context).takeUnretainedValue().received(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceSetDispatchQueue(device, queue)
        IOHIDDeviceSetCancelHandler(device) { [self] in withExtendedLifetime((self, device)) {} }
        devices[Self.key(device)] = device
        IOHIDDeviceActivate(device)
        state = .live
    }

    private func releaseDevice(_ device: IOHIDDevice) {
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDDeviceCancel(device)
    }

    private func disconnected(_ device: IOHIDDevice) {
        guard devices.removeValue(forKey: Self.key(device)) != nil else { return }
        releaseDevice(device)
        // Gone mid-press: that release never comes.
        resetTaps()
        if devices.isEmpty { state = .waiting }
    }

    private func received(_ value: IOHIDValue) {
        guard manager != nil else { return }
        let element = IOHIDValueGetElement(value)
        let usage = IOHIDElementGetUsage(element)
        guard IOHIDElementGetUsagePage(element) == UInt32(MicButtonHID.consumerPage),
              MicButtonHID.buttonUsages.contains(usage) else { return }
        let device = Self.key(IOHIDElementGetDevice(element))
        guard devices[device] != nil else { return }
        if device != tappedDevice {
            resetTaps()
            tappedDevice = device
        }
        let key = MicButtonEdges.Key(device: device, usage: usage)
        guard let isDown = edges.update(key, isDown: IOHIDValueGetIntegerValue(value) != 0) else { return }
        let stamp = IOHIDValueGetTimeStamp(value)
        let time = stamp == 0 ? Self.now() : Self.seconds(hostTime: stamp)
        let taps = isDown ? counter.press(at: time) : counter.release(at: time)
        if let taps { onTaps(taps, time) }
        if isDown, counter.isStartingGroup { onGroupStart(time) }
        armTimer()
    }

    private func armTimer() {
        timerGeneration += 1
        guard let deadline = counter.deadline else { return }
        let expected = timerGeneration
        queue.asyncAfter(deadline: .now() + max(0, deadline - Self.now()) + Self.timerSlack) { [weak self] in
            guard let self, self.timerGeneration == expected else { return }
            let now = Self.now()
            if let taps = self.counter.expire(at: now) { self.onTaps(taps, now) }
        }
    }

    // MARK: - Helpers

    private static func key(_ device: IOHIDDevice) -> UInt {
        UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
    }

    private static func now() -> TimeInterval { seconds(hostTime: mach_absolute_time()) }

    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    private static func seconds(hostTime: UInt64) -> TimeInterval {
        Double(hostTime) * secondsPerTick
    }
}
