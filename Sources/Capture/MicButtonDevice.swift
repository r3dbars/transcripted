// MicButtonDevice.swift
// Which connected HID devices have a button the mic-button setting can use,
// and how to match one. Reads the registry only: nothing is opened here.

import Foundation
import IOKit
import IOKit.hid

struct MicButtonDevice: Equatable, Hashable, Sendable {
    let vendorID: Int
    let productID: Int
    let name: String

    var choice: MicButtonChoice { .device(vendorID: vendorID, productID: productID) }
}

/// The facts about one HID interface that decide whether it's offered.
struct MicButtonHIDInterface: Equatable, Sendable {
    var vendorID: Int
    var productID: Int
    var name: String
    var isBuiltIn = false
    var primaryUsagePage: Int
    var primaryUsage: Int
    var isKeyboardOrMouse = false
    /// A consumer control, even if that isn't its first purpose.
    var hasConsumerControl = false
    var consumerUsages: Set<UInt32> = []
}

enum MicButtonHID {
    static let djiVendorID = 0x2CA3
    static let consumerPage = 0x0C
    static let consumerControl = 0x01

    /// Volume Up and Down, which DJI mics send for their linking button, and
    /// Play/Pause, which headset buttons send.
    static let buttonUsages: Set<UInt32> = [0xE9, 0xEA, 0xCD]

    /// Devices worth offering. While it's on, the chosen device's buttons stop
    /// reaching the Mac, so a keyboard or mouse (or a hub receiver that carries
    /// one) is never offered, and neither is a button deck, which claims to be
    /// a consumer control but has none of these buttons. A paired DJI mic can
    /// have a different primary usage, but the same safety checks still apply.
    static func candidates(_ interfaces: [MicButtonHIDInterface]) -> [MicButtonDevice] {
        var seen: Set<[Int]> = []
        return interfaces
            .filter {
                guard !$0.consumerUsages.isDisjoint(with: buttonUsages) else { return false }
                guard !$0.isBuiltIn, $0.vendorID > 0,
                      mayTake(.device(vendorID: $0.vendorID, productID: $0.productID), interfaces) else { return false }
                if $0.vendorID == djiVendorID { return $0.hasConsumerControl }
                return $0.primaryUsagePage == consumerPage && $0.primaryUsage == consumerControl
            }
            .filter { seen.insert([$0.vendorID, $0.productID]).inserted }
            .map { MicButtonDevice(vendorID: $0.vendorID, productID: $0.productID, name: $0.name) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// False if any part of the chosen device types or points.
    static func mayTake(_ choice: MicButtonChoice, _ interfaces: [MicButtonHIDInterface]) -> Bool {
        return !interfaces.contains { device in
            guard device.isKeyboardOrMouse || device.isBuiltIn else { return false }
            switch choice {
            case .automatic: return device.vendorID == djiVendorID
            case let .device(vendorID, productID):
                return device.vendorID == vendorID && device.productID == productID
            }
        }
    }

    /// Check the callback device itself and require positive registry evidence.
    /// A missing inventory or a sibling keyboard must never authorize a grab.
    static func canOpen(_ device: MicButtonHIDInterface, for choice: MicButtonChoice,
                        inventory: [MicButtonHIDInterface]) -> Bool {
        let model = MicButtonChoice.device(vendorID: device.vendorID, productID: device.productID)
        guard choice == model || (choice == .automatic && device.vendorID == djiVendorID),
              candidates([device]).first?.choice == model else { return false }
        return candidates(inventory).contains { $0.choice == model }
    }

    /// The IOKit match for a choice: only its consumer-control interface, so
    /// the mic's audio is untouched.
    static func matching(_ choice: MicButtonChoice) -> [String: Int] {
        func consumerInterface(of vendorID: Int) -> [String: Int] {
            // Same split as `candidates`.
            let isDJI = vendorID == djiVendorID
            return [
                kIOHIDVendorIDKey: vendorID,
                isDJI ? kIOHIDDeviceUsagePageKey : kIOHIDPrimaryUsagePageKey: consumerPage,
                isDJI ? kIOHIDDeviceUsageKey : kIOHIDPrimaryUsageKey: consumerControl,
            ]
        }
        switch choice {
        case .automatic:
            return consumerInterface(of: djiVendorID)
        case let .device(vendorID, productID):
            return consumerInterface(of: vendorID).merging([kIOHIDProductIDKey: productID]) { $1 }
        }
    }

    static func connectedDevices() -> [MicButtonDevice] { candidates(connectedInterfaces()) }

    /// Walks the registry. Takes a tenth of a second or so: never on main.
    static func connectedInterfaces() -> [MicButtonHIDInterface] {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var interfaces: [MicButtonHIDInterface] = []
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }
            guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { return [] }
            interfaces.append(interface(of: device))
        }
        return IOIteratorIsValid(iterator) != 0 ? interfaces : []
    }

    static func interface(of device: IOHIDDevice) -> MicButtonHIDInterface {
        func number(_ key: String) -> Int {
            (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue ?? 0
        }
        let elements = IOHIDDeviceCopyMatchingElements(
            device, [kIOHIDElementUsagePageKey: consumerPage] as CFDictionary, IOOptionBits(kIOHIDOptionsTypeNone)
        ) as? [IOHIDElement] ?? []
        return MicButtonHIDInterface(
            vendorID: number(kIOHIDVendorIDKey),
            productID: number(kIOHIDProductIDKey),
            name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Unnamed device",
            isBuiltIn: number(kIOHIDBuiltInKey) != 0,
            primaryUsagePage: number(kIOHIDPrimaryUsagePageKey),
            primaryUsage: number(kIOHIDPrimaryUsageKey),
            isKeyboardOrMouse: [kHIDUsage_GD_Keyboard, kHIDUsage_GD_Mouse, kHIDUsage_GD_Pointer].contains {
                IOHIDDeviceConformsTo(device, UInt32(kHIDPage_GenericDesktop), UInt32($0))
            },
            hasConsumerControl: IOHIDDeviceConformsTo(device, UInt32(consumerPage), UInt32(consumerControl)),
            consumerUsages: Set(elements.map(IOHIDElementGetUsage))
        )
    }
}
