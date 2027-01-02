// MicButtonTests.swift
// Taps on a wireless mic's button: how they're counted, what each count does,
// which devices are offered, and when a dictation can be undone.

import ApplicationServices
import Carbon
import Foundation

func testMicButton() {
    /// Plays presses as (down, up) seconds through the counter the way the
    /// listener does: the timer fires at each deadline unless a press beat it.
    func taps(_ presses: [(Double, Double)], upTo mostTaps: MicButtonTaps = .triple, timerRuns: Bool = true) -> [MicButtonTaps] {
        var counter = MicButtonTapCounter(mostTaps: mostTaps)
        var result: [MicButtonTaps] = []
        for (down, up) in presses {
            if timerRuns, let deadline = counter.deadline, deadline < 100 + down,
               let done = counter.expire(at: deadline) { result.append(done) }
            if let done = counter.press(at: 100 + down) { result.append(done) }
            if let done = counter.release(at: 100 + up) { result.append(done) }
        }
        if let deadline = counter.deadline, let done = counter.expire(at: deadline) { result.append(done) }
        return result
    }

    runSuite("Mic button — one, two and three taps") {
        assertEqual(taps([(0, 0.11)]), [.single])
        assertEqual(taps([(0, 0.11), (0.3, 0.41)]), [.double])
        assertEqual(taps([(0, 0.11), (0.3, 0.41), (0.6, 0.71)]), [.triple])
    }

    runSuite("Mic button — four taps, sent the way DJI receivers do: down and up 1 ms apart") {
        let four = [0, 0.3, 0.6, 0.9].map { ($0, $0 + 0.001) }
        for count in 1...4 {
            assertEqual(taps(Array(four.prefix(count)), upTo: .quadruple), [MicButtonTaps(rawValue: count)!])
        }
    }

    runSuite("Mic button — with nothing set for more taps, a tap acts right away") {
        var counter = MicButtonTapCounter(mostTaps: .single)
        _ = counter.press(at: 10)
        assertEqual(counter.release(at: 10.001), .single)
        assertNil(counter.deadline)
        assertEqual(taps([(0, 0.001), (0.2, 0.201)], upTo: .single), [.single], "a stray second tap doesn't stop it again")
        assertEqual(taps([(0, 0.001), (0.2, 0.201)], upTo: .double), [.double])
    }

    runSuite("Mic button — a single or double waits, a triple doesn't") {
        var counter = MicButtonTapCounter(mostTaps: .triple)
        _ = counter.press(at: 10)
        assertNil(counter.deadline, "nothing is decided while the button is down")
        assertNil(counter.release(at: 10.1))
        assertEqual(counter.deadline, 10 + MicButtonTapCounter.tapWindow)
        assertNil(counter.expire(at: 10.39), "still time for a second tap")
        assertNil(counter.press(at: 10.399), "a tap just inside the window joins the group")
        assertNil(counter.release(at: 10.5))
        assertNil(counter.press(at: 10.7))
        assertEqual(counter.release(at: 10.8), .triple)
        assertNil(counter.deadline)
        assertNil(counter.expire(at: 11.5), "and it fires once")
    }

    runSuite("Mic button — only the first press of a group starts it") {
        var counter = MicButtonTapCounter(mostTaps: .triple)
        assertFalse(counter.isStartingGroup)
        _ = counter.press(at: 10)
        assertTrue(counter.isStartingGroup)
        _ = counter.release(at: 10.001)
        assertFalse(counter.isStartingGroup)
        _ = counter.press(at: 10.2)
        assertFalse(counter.isStartingGroup, "the second tap keeps the first one's moment")
        _ = counter.release(at: 10.201)
        assertEqual(counter.press(at: 11), .double)
        assertTrue(counter.isStartingGroup, "a late press ends one group and starts the next")
    }

    runSuite("Mic button — taps too far apart are separate") {
        assertEqual(taps([(0, 0.1), (0.5, 0.6)]), [.single, .single])
        assertEqual(taps([(0, 0.1), (0.3, 0.4), (0.9, 1.0)]), [.double, .single])
        // The next press can be handled before a late timer; the first group still counts.
        assertEqual(taps([(0, 0.1), (0.5, 0.6)], timerRuns: false), [.single, .single])
    }

    runSuite("Mic button — a slow press still leaves time for the next one") {
        assertEqual(taps([(0, 0.38), (0.5, 0.6)]), [.double])
    }

    runSuite("Mic button — holds, bounces and a fourth tap never act") {
        assertEqual(taps([(0, 2.0)]), [], "DJI's pairing hold")
        assertEqual(taps([(0, 0.1), (0.3, 1.5)]), [], "a hold cancels the tap before it")
        assertEqual(taps([(0, 0.05), (0.06, 0.12)]), [.single], "a bouncy contact is one tap")
        assertEqual(taps([(0, 0.1), (0.3, 0.4), (0.6, 0.7), (0.9, 1.0)]), [.triple])
        assertEqual(taps([(0, 0.1), (0.3, 0.4), (0.6, 0.7), (1.5, 1.6)]), [.triple, .single])
    }

    runSuite("Mic button — taps found long after the fact are dropped") {
        var counter = MicButtonTapCounter(mostTaps: .triple)
        _ = counter.press(at: 5)
        _ = counter.release(at: 5.1)
        assertNil(counter.expire(at: 9), "a stalled Mac must not press Return seconds later")
        assertNil(counter.deadline)
    }

    runSuite("Mic button — Volume Up and Down together are one press") {
        var edges = MicButtonEdges()
        let up = MicButtonEdges.Key(device: 1, usage: 0xE9)
        let down = MicButtonEdges.Key(device: 1, usage: 0xEA)
        assertEqual(edges.update(up, isDown: true), true)
        assertNil(edges.update(up, isDown: true), "a repeated report isn't a new press")
        assertNil(edges.update(down, isDown: true))
        assertNil(edges.update(up, isDown: false))
        assertEqual(edges.update(down, isDown: false), false)
        assertNil(edges.update(down, isDown: false))
    }

    typealias Phase = MicButtonRoute.Phase
    typealias DictationAction = MicButtonRoute.DictationAction
    let take = UUID(), laterTake = UUID()
    func moment(_ phase: Phase, _ session: UUID? = nil, app: Int32 = 42) -> MicButtonRoute.Moment {
        MicButtonRoute.Moment(phase: phase, sessionID: session ?? take, frontmostPID: app)
    }
    func steady(_ command: MicButtonCommand, _ phase: Phase) -> MicButtonRoute.Action? {
        MicButtonRoute.action(command, began: moment(phase), now: moment(phase))
    }

    runSuite("Mic button — what each command does while dictation is idle, listening or finishing") {
        let expected: [(MicButtonCommand, DictationAction, DictationAction, DictationAction)] = [
            (.dictation, .toggleDictation, .toggleDictation, .toggleDictation),
            (.send, .send, .stopThenSend, .sendWhenPasted),
            (.undo, .undoLastDictation, .discardTake, .undoWhenPasted),
        ]
        for (command, idle, listening, finishing) in expected {
            assertEqual(steady(command, .idle), .dictation(idle))
            assertEqual(steady(command, .listening), .dictation(listening))
            assertEqual(steady(command, .finishing), .dictation(finishing))
        }
        let shortcut = PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_F19))
        for phase in [Phase.idle, .listening, .finishing] {
            assertEqual(steady(.shortcut(shortcut), phase), .pressShortcut(shortcut))
            assertEqual(steady(.skydive, phase), .pressShortcut(MicButtonCommand.skydiveShortcut))
            assertEqual(steady(.openApp(bundleID: "a.b", name: "B"), phase), .openApp(bundleID: "a.b"))
            assertNil(steady(.nothing, phase))
        }
        assertEqual(MicButtonRoute.Action.openApp(bundleID: "a.b").logName, "open_app", "the log never says which app")
    }

    runSuite("Mic button — taps keep their meaning when the take changes while they're counted") {
        func action(_ command: MicButtonCommand, _ began: MicButtonRoute.Moment, _ now: MicButtonRoute.Moment) -> MicButtonRoute.Action? {
            MicButtonRoute.action(command, began: began, now: now)
        }
        assertEqual(action(.send, moment(.finishing), moment(.idle)), .dictation(.sendThisTake), "not a bare Return")
        assertEqual(action(.send, moment(.listening), moment(.finishing)), .dictation(.sendWhenPasted))
        assertNil(action(.send, moment(.listening), moment(.listening, app: 7)), "stopping would paste and send in the new app")
        for later in [Phase.finishing, .idle] {
            assertNil(action(.send, moment(.listening), moment(later, app: 7)), "stopped by a key press in the new app")
        }
        assertEqual(action(.send, moment(.finishing), moment(.finishing, app: 7)), .dictation(.sendWhenPasted), "Auto Enter checks where it goes")
        assertNil(action(.send, moment(.finishing), moment(.listening, laterTake)), "a newer take isn't sent by old taps")
        assertNil(action(.send, moment(.idle), moment(.idle, app: 7)), "another app came to the front")
        let selectAll = PhysicalDictationTriggerBinding(
            keyCode: UInt32(kVK_ANSI_A), modifiers: PhysicalDictationTriggerModifiers.command
        )
        assertNil(action(.shortcut(selectAll), moment(.idle, app: 101), moment(.idle, app: 202)))
        assertEqual(action(.shortcut(selectAll), moment(.idle, app: 101), moment(.idle, app: 101)), .pressShortcut(selectAll))
        assertNil(action(.send, moment(.idle), moment(.listening, laterTake)))
        assertEqual(action(.undo, moment(.finishing), moment(.idle)), .dictation(.undoThisTake), "not an older one")
        assertNil(action(.undo, moment(.finishing), moment(.idle, laterTake)))
        assertNil(action(.undo, moment(.idle), moment(.listening, laterTake)), "a new take isn't thrown away")
        assertNil(action(.dictation, moment(.listening), moment(.idle)), "a tap to stop never starts one")
        assertNil(action(.dictation, moment(.idle), moment(.listening, laterTake)), "a tap to start never stops one")
        assertEqual(action(.dictation, moment(.finishing), moment(.idle)), .dictation(.toggleDictation))
    }

    runSuite("Mic button — tap to dictate, two to send, three to undo, four for Skydive, until changed") {
        let suite = "mic-button-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = MicButtonPreferences.commands(userDefaults: defaults)
        assertEqual(MicButtonTaps.allCases.map { initial[$0] }, [.dictation, .send, .undo, .skydive])
        assertEqual(initial.mostTaps, .quadruple)
        assertEqual(PhysicalDictationTriggerPreferences.displayString(for: MicButtonCommand.skydiveShortcut), "⌃Space")

        let picked: [MicButtonCommand] = [
            .shortcut(PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_RightOption))),
            .openApp(bundleID: "com.example.app", name: "Notes: Work"),
            .shortcut(PhysicalDictationTriggerBinding(
                keyCode: UInt32(kVK_ANSI_J), modifiers: PhysicalDictationTriggerModifiers.command | PhysicalDictationTriggerModifiers.shift
            )),
            .nothing,
        ]
        for (taps, command) in zip(MicButtonTaps.allCases, picked) {
            MicButtonPreferences.setCommand(command, for: taps, userDefaults: defaults)
        }
        let saved = MicButtonPreferences.commands(userDefaults: defaults)
        assertEqual(MicButtonTaps.allCases.map { saved[$0] }, picked)
        assertEqual(saved.mostTaps, .triple)

        for broken in ["", "shortcut:abc:1", "shortcut:9999:1", "shortcut:49", "app::Name", "launch_missiles"] {
            defaults.set(broken, forKey: MicButtonPreferences.commandKey(.double))
            assertEqual(MicButtonPreferences.commands(userDefaults: defaults)[.double], .send, "\(broken) falls back")
        }
    }

    runSuite("Mic button — keys it presses are marked, and carry the recorded modifiers") {
        let chord = MicButtonKeystroke.events(for: MicButtonCommand.skydiveShortcut)
        assertEqual(chord.map(\.type), [.keyDown, .keyUp])
        for event in chord {
            assertEqual(event.getIntegerValueField(.keyboardEventKeycode), Int64(kVK_Space))
            assertEqual(event.flags.rawValue, CGEventFlags.maskControl.rawValue)
            assertTrue(MicButtonKeystroke.isOurs(event))
        }
        // Right Option by itself.
        let modifier = MicButtonKeystroke.events(for: PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_RightOption)))
        assertEqual(modifier.map(\.type), [.flagsChanged, .flagsChanged])
        assertEqual(modifier.map { $0.flags.contains(.maskAlternate) }, [true, false])

        let typed = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Space), keyDown: true)!
        assertFalse(MicButtonKeystroke.isOurs(typed))
    }

    runSuite("Mic button — undo only touches the dictation it's about") {
        let field = AXUIElementCreateApplication(getpid())
        func canUndo(
            outcome: TextPasteOutcome = .pasted, sent: Bool = false, undone: Bool = false, target: Int32? = 42,
            front: Int32 = 42, inputCount: UInt32 = 100, confirmed: Bool = true,
            focusedPID: pid_t = 42, moved: Bool = false
        ) -> Bool {
            DictationDeliveredTake(
                sessionID: UUID(), target: DictationPasteTarget(processIdentifier: target, bundleIdentifier: nil),
                confirmedField: confirmed ? field : nil, insertion: .init(outcome), sent: sent, inputCount: 100, undone: undone
            ).canUndo(frontmostPID: front, inputCount: inputCount, focusedPID: focusedPID,
                      focusedField: moved ? AXUIElementCreateSystemWide() : field)
        }
        assertTrue(canUndo())
        assertFalse(canUndo(moved: true), "focus advanced without a click in the same app")
        assertFalse(canUndo(confirmed: false), "no field was confirmed at paste time")
        assertFalse(canUndo(focusedPID: 7), "the focused element belongs to another app")
        assertFalse(canUndo(inputCount: 101), "one key or click since: ⌘Z would undo that")
        assertFalse(canUndo(front: 7), "another app is in front")
        assertFalse(canUndo(outcome: .likelyPasted), "a clipboard read alone must not authorize Undo of an unrelated edit")
        assertFalse(canUndo(outcome: .copied("", reason: .focusChanged)))
        assertFalse(canUndo(sent: true))
        assertFalse(canUndo(undone: true), "a second undo must not take back older work")
        assertFalse(canUndo(target: nil))
    }

    runSuite("Mic button — offers mics and remotes, never a keyboard or a button deck") {
        func interface(
            _ vendor: Int, _ product: Int, _ name: String, page: Int = 0x0C, usage: Int = 1,
            keyboard: Bool = false, builtIn: Bool = false, consumer: Bool = true,
            usages: Set<UInt32> = [0xE9, 0xEA]
        ) -> MicButtonHIDInterface {
            MicButtonHIDInterface(
                vendorID: vendor, productID: product, name: name, isBuiltIn: builtIn,
                primaryUsagePage: page, primaryUsage: usage, isKeyboardOrMouse: keyboard,
                hasConsumerControl: consumer, consumerUsages: usages
            )
        }
        let offered = MicButtonHID.candidates([
            interface(0x2CA3, 0x4011, "Wireless Mic Rx"),
            interface(0x2CA3, 0x4011, "Wireless Mic Rx"),
            interface(10, 1, "USB headset", usages: [0xCD]),
            interface(20, 1, "Button deck", usages: [0xFF00]),
            interface(30, 1, "Keyboard media keys"),
            interface(30, 1, "Keyboard", page: 1, usage: 6, keyboard: true, usages: []),
            interface(40, 1, "Mouse receiver", page: 1, usage: 2),
            interface(45, 1, "Mouse that leads with its volume wheel", keyboard: true),
            interface(50, 1, "Built in", builtIn: true),
            interface(0, 0, "Headset"),
        ])
        assertEqual(offered.map(\.name), ["USB headset", "Wireless Mic Rx"])

        let combo = [interface(30, 1, "Keyboard", page: 1, usage: 6, keyboard: true), interface(10, 1, "USB headset")]
        assertFalse(MicButtonHID.mayTake(.device(vendorID: 30, productID: 1), combo), "a saved choice is checked again")
        assertTrue(MicButtonHID.mayTake(.device(vendorID: 10, productID: 1), combo))
        assertTrue(MicButtonHID.mayTake(.automatic, combo))

        // A mic paired over Bluetooth can describe itself some other way first.
        let paired = MicButtonHID.candidates([
            interface(0x2CA3, 0xB00D, "Mic", page: 0x0B, usage: 5),
            interface(0x2CA3, 0xB010, "Keyboard", keyboard: true),
            interface(0x2CA3, 0xB00E, "Not a button", page: 0xFF00, consumer: false),
            interface(0x2CA3, 0xB00F, "No volume keys", usages: [0xE2]),
        ])
        assertEqual(paired.map(\.productID), [0xB00D])
        let keyboard = [interface(0x2CA3, 1, "Keyboard", keyboard: true)]
        let mic = interface(0x2CA3, 1, "Mic")
        assertFalse(MicButtonHID.canOpen(mic, for: .automatic, inventory: []))
        assertFalse(MicButtonHID.canOpen(mic, for: .automatic, inventory: keyboard + [mic]))
        assertFalse(MicButtonHID.canOpen(keyboard[0], for: .automatic, inventory: [mic]))
        assertTrue(MicButtonHID.canOpen(mic, for: .automatic, inventory: [mic]))
        assertFalse(MicButtonHID.mayTake(.automatic, keyboard))
        assertFalse(MicButtonHID.mayTake(.device(vendorID: 0x2CA3, productID: 1), keyboard))
        assertTrue(MicButtonHID.mayTake(.device(vendorID: 0x2CA3, productID: 2), keyboard))
    }

    runSuite("Mic button — matches only the consumer-control interface") {
        let any = MicButtonHID.matching(.automatic)
        assertEqual(any["VendorID"], 0x2CA3)
        assertNil(any["ProductID"], "each DJI model has its own product ID")
        let one = MicButtonHID.matching(.device(vendorID: 10, productID: 1))
        assertEqual(one["VendorID"], 10)
        assertEqual(one["ProductID"], 1)
        assertEqual(one["PrimaryUsagePage"], 0x0C)
        assertEqual(one["PrimaryUsage"], 1)
        for match in [any, MicButtonHID.matching(.device(vendorID: 0x2CA3, productID: 0xB00D))] {
            assertEqual(match["DeviceUsagePage"], 0x0C)
            assertEqual(match["DeviceUsage"], 1)
            assertNil(match["PrimaryUsage"], "offered and matched by the same rule")
        }
    }

    runSuite("Mic button — off by default, and the chosen device survives a relaunch") {
        let suite = "mic-button-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        assertFalse(MicButtonPreferences.isEnabled(userDefaults: defaults))
        assertEqual(MicButtonPreferences.choice(userDefaults: defaults), .automatic)
        MicButtonPreferences.setEnabled(true, userDefaults: defaults)
        MicButtonPreferences.setChoice(.device(vendorID: 0x2CA3, productID: 0x4015), userDefaults: defaults)
        assertTrue(MicButtonPreferences.isEnabled(userDefaults: defaults))
        assertEqual(MicButtonPreferences.choice(userDefaults: defaults), .device(vendorID: 0x2CA3, productID: 0x4015))
        defaults.set("garbage", forKey: MicButtonPreferences.choiceKey)
        assertEqual(MicButtonPreferences.choice(userDefaults: defaults), .automatic)
    }

    runSuite("Posted ⌘Z and ⌘V find their letter on other keyboard layouts") {
        func layout(_ id: String) -> TISInputSource? {
            let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
            return (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first
        }
        guard let us = layout("com.apple.keylayout.US"), let german = layout("com.apple.keylayout.German"),
              let dvorak = layout("com.apple.keylayout.Dvorak") else {
            assertTrue(false, "macOS ships these layouts")
            return
        }
        assertEqual(shortcutKeyCode(for: .undo, in: us), CGKeyCode(kVK_ANSI_Z))
        assertEqual(shortcutKeyCode(for: .undo, in: german), CGKeyCode(kVK_ANSI_Y), "Z and Y swap: ANSI Z would redo or do nothing")
        assertEqual(shortcutKeyCode(for: .paste, in: german), CGKeyCode(kVK_ANSI_V))
        assertEqual(shortcutKeyCode(for: .paste, in: dvorak), CGKeyCode(kVK_ANSI_Period))
    }
}
