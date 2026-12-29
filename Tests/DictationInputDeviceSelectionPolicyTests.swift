// DictationInputDeviceSelectionPolicyTests.swift
// Dictation avoids flipping a Bluetooth headset into call mode by steering to
// a local mic when allowed, skips a closed MacBook's lid mic, honors a user's
// chosen mic, never warms up AVAudioEngine on a Bluetooth default input, and
// verifies AUHAL device binding cleanly.

import Foundation

func testDictationInputDeviceSelectionPolicy() {
    let airPodsInput = device(1, "AirPods Pro", .bluetooth, uid: "airpods-in")
    let airPodsOutput = device(2, "AirPods Pro", .bluetooth, inputChannels: 0, uid: "airpods-out")
    let macMic = device(3, "MacBook Pro Microphone", .builtIn, uid: "mac-mic")
    let usbMic = device(4, "Shure MV7", .usb, uid: "mv7")
    let displayMic = device(5, "Studio Display Microphone", .usb, uid: "display")
    let speakers = device(6, "MacBook Pro Speakers", .builtIn, inputChannels: 0, uid: "speakers")
    let loopback = device(7, "BlackHole 2ch", .virtual, inputChannels: 2, uid: "blackhole")

    runSuite("Dictation Bluetooth start retries follow the selected mic") {
        var failures = DictationBluetoothStartFailures()
        func failed(_ input: DictationAudioDevice?) -> Bool {
            failures.shouldStop(input: input, currentInput: input, failure: .audioEngineStartFailed)
        }
        let other = device(8, "Headset", .bluetoothLE)
        assertFalse(failed(airPodsInput))
        assertFalse(failed(airPodsInput))
        assertFalse(failures.shouldStop(input: airPodsInput, currentInput: airPodsInput, failure: nil),
                    "a deferred start isn't a failed open")
        assertFalse(failed(airPodsInput))
        assertFalse(failed(airPodsInput))
        assertFalse(failures.shouldStop(input: other, currentInput: airPodsInput, failure: .audioEngineStartTimedOut),
                    "a route switch during an open resets the count")
        assertFalse(failed(airPodsInput))
        assertFalse(failed(airPodsInput))
        assertFalse(failed(other), "a new headset gets its own retries")
        assertFalse(failed(other))
        assertTrue(failed(other), "stop after the post-recovery retry")
        for input in [macMic, usbMic, loopback, device(9, "Aggregate", .aggregate), nil] {
            for _ in 0..<4 {
                assertFalse(failed(input))
            }
            assertFalse(failed(airPodsInput))
            assertFalse(failed(airPodsInput))
        }
    }

    runSuite("Dictation microphone timeout gives a hint for the actual input") {
        func message(_ route: [String: String]) -> String {
            DictationMicrophoneTimeoutPresentationPolicy.message(
                deviceName: "", startAttempts: 3, inputFormatReady: true, routeContext: route
            )
        }
        assertEqual(message(["selected_input_class": "bluetooth"]),
                    "Bluetooth mic didn't start. Reconnect it or choose another mic.")
        assertEqual(message(["default_input_class": "bluetooth", "default_output_class": "bluetooth",
                             "selected_input_class": "built_in", "selection_overrode_default": "true",
                             "selection_reason": "preferredBuiltInForBluetoothHeadset"]),
                    "Built-in mic unavailable. Choose another input.")
        assertEqual(message(["selected_input_class": "external", "default_output_class": "bluetooth"]),
                    "Mic didn't start. Try again or choose another input.")
    }

    runSuite("DictationInputDeviceSelectionPolicy — AirPods default picks MacBook mic over display mic") {
        let followedByDefault = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: airPodsOutput,
            availableInputs: [airPodsInput, macMic]
        )
        assertEqual(followedByDefault.selectedInput, airPodsInput, "default mode follows macOS unless built-in steering is opted in")
        assertEqual(followedByDefault.reason, .defaultIsSafe)

        let steered = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: airPodsOutput,
            availableInputs: [airPodsInput, displayMic, macMic],
            prefersBuiltInBluetoothInput: true
        )
        assertEqual(steered.selectedInput, macMic, "MacBook built-in mic should outrank display mic")
        assertEqual(steered.reason, .preferredBuiltInForBluetoothHeadset)
        assertTrue(steered.didOverrideDefault)

        for transport in [DictationAudioTransport.bluetooth, .bluetoothLE] {
            let sonyIn = device(10, "WH-1000XM5", transport, uid: "sony-in")
            let sonyOut = device(11, "WH-1000XM5", transport, inputChannels: 0, uid: "sony-out")
            assertEqual(DictationInputDeviceSelectionPolicy.deviceClass(for: sonyIn), "bluetooth")
            let picked = DictationInputDeviceSelectionPolicy.selection(
                defaultInput: sonyIn,
                defaultOutput: sonyOut,
                availableInputs: [sonyIn, macMic],
                prefersBuiltInBluetoothInput: true
            )
            assertEqual(picked.selectedInput, macMic, "Bluetooth transport alone should trigger Mac mic steering")
            assertEqual(picked.reason, .preferredBuiltInForBluetoothHeadset)
        }
    }

    runSuite("DictationInputDeviceSelectionPolicy — keeps AirPods when output is not Bluetooth or no fallback exists") {
        let nonBluetoothOut = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: speakers,
            availableInputs: [airPodsInput, macMic],
            prefersBuiltInBluetoothInput: true
        )
        assertEqual(nonBluetoothOut.selectedInput, airPodsInput, "keep Bluetooth input when output is speakers")
        assertEqual(nonBluetoothOut.reason, .defaultIsSafe)
        assertFalse(nonBluetoothOut.didOverrideDefault)

        let safeUSB = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: usbMic,
            defaultOutput: airPodsOutput,
            availableInputs: [usbMic, macMic],
            prefersBuiltInBluetoothInput: true
        )
        assertEqual(safeUSB.selectedInput, usbMic, "keep safe USB mic as default")
        assertEqual(safeUSB.reason, .defaultIsSafe)

        let noBuiltIn = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: airPodsOutput,
            availableInputs: [airPodsInput, usbMic],
            prefersBuiltInBluetoothInput: true
        )
        assertEqual(noBuiltIn.selectedInput, airPodsInput)
        assertEqual(noBuiltIn.reason, .noBuiltInFallbackAvailable)

        let suppressed = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: airPodsOutput,
            availableInputs: [airPodsInput, macMic],
            prefersBuiltInBluetoothInput: true,
            allowsBuiltInBluetoothFallback: false
        )
        assertEqual(suppressed.selectedInput, airPodsInput)
        assertEqual(suppressed.reason, .builtInFallbackSuppressedForRecoveryAttempt)
    }

    runSuite("DictationInputDeviceSelectionPolicy — closed lid skips MacBook mic, including a chosen one") {
        let withDisplay = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: airPodsOutput,
            availableInputs: [airPodsInput, macMic, displayMic],
            prefersBuiltInBluetoothInput: true,
            lidClosed: true
        )
        assertEqual(withDisplay.selectedInput, displayMic, "closed lid should skip MacBook mic and pick Studio Display")
        assertEqual(withDisplay.reason, .preferredBuiltInForBluetoothHeadset)

        let macOnly = DictationInputDeviceSelectionPolicy.selection(
            defaultInput: airPodsInput,
            defaultOutput: airPodsOutput,
            availableInputs: [airPodsInput, macMic],
            prefersBuiltInBluetoothInput: true,
            lidClosed: true
        )
        assertEqual(macOnly.selectedInput, airPodsInput)
        assertEqual(macOnly.reason, .noBuiltInFallbackAvailable, "closed MacBook mic must not be picked as fallback")

        let chosenMacClosed = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: macMic.uid,
            lidClosed: true,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: [airPodsInput, macMic, usbMic],
                    prefersBuiltInBluetoothInput: prefers,
                    lidClosed: true
                )
            },
            availableInputs: { [airPodsInput, macMic, usbMic] }
        )
        assertEqual(chosenMacClosed?.selectedInput, usbMic, "closed lid skips a chosen MacBook mic and falls back to USB")
        assertEqual(chosenMacClosed?.reason, .preferredExternalForBluetoothHeadset)

        let chosenUSBClosed = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: usbMic.uid,
            lidClosed: true,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: [airPodsInput, macMic, displayMic, usbMic],
                    prefersBuiltInBluetoothInput: prefers,
                    lidClosed: true
                )
            },
            availableInputs: { [airPodsInput, macMic, displayMic, usbMic] }
        )
        assertEqual(chosenUSBClosed?.selectedInput, usbMic, "user-chosen external mic still wins when lid is closed")
        assertEqual(chosenUSBClosed?.reason, .preferredUserChosenForBluetoothHeadset)
    }

    runSuite("PinnedDictationInputPolicy — user-picked USB mic wins over headset and safe default, and never uses virtual loopback") {
        let allInputs = [airPodsInput, macMic, usbMic, loopback]
        let chosenOverHeadset = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: usbMic.uid,
            lidClosed: false,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: allInputs,
                    prefersBuiltInBluetoothInput: prefers
                )
            },
            availableInputs: { allInputs }
        )
        assertEqual(chosenOverHeadset?.selectedInput, usbMic, "chosen USB mic wins over built-in when steering off AirPods")
        assertEqual(chosenOverHeadset?.reason, .preferredUserChosenForBluetoothHeadset)

        let chosenOverSafe = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: usbMic.uid,
            lidClosed: false,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: macMic,
                    defaultOutput: speakers,
                    availableInputs: [macMic, usbMic],
                    prefersBuiltInBluetoothInput: prefers
                )
            },
            availableInputs: { [macMic, usbMic] }
        )
        assertEqual(chosenOverSafe?.selectedInput, usbMic, "chosen USB mic wins over safe macOS default")
        assertEqual(chosenOverSafe?.reason, .userChosenInput)
        assertTrue(chosenOverSafe.map(PinnedDictationInputPolicy.recorderIsRequired(for:)) == true)

        let bluetoothChoiceIgnored = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: airPodsInput.uid,
            lidClosed: false,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: [airPodsInput, macMic],
                    prefersBuiltInBluetoothInput: prefers
                )
            },
            availableInputs: { [airPodsInput, macMic] }
        )
        assertEqual(bluetoothChoiceIgnored?.selectedInput, macMic, "a saved Bluetooth UID never puts the headset back in call mode")

        let followMacOS = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: true,
            chosenUID: usbMic.uid,
            lidClosed: false,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: allInputs,
                    prefersBuiltInBluetoothInput: prefers
                )
            },
            availableInputs: { allInputs }
        )
        assertEqual(followMacOS?.selectedInput, airPodsInput, "explicit follow-macOS keeps the Bluetooth input")
        assertEqual(followMacOS?.reason, .defaultIsSafe)

        let macMiniInputs = [airPodsInput, usbMic, loopback]
        let externalFallback = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: nil,
            lidClosed: false,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: macMiniInputs,
                    prefersBuiltInBluetoothInput: prefers
                )
            },
            availableInputs: { macMiniInputs }
        )
        assertEqual(externalFallback?.selectedInput, usbMic, "USB mic stands in on Macs with no built-in mic")
        assertEqual(externalFallback?.reason, .preferredExternalForBluetoothHeadset)

        let onlyLoopback = try? PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: false,
            chosenUID: nil,
            lidClosed: false,
            excludingDeviceID: nil,
            automaticSelection: { prefers in
                DictationInputDeviceSelectionPolicy.selection(
                    defaultInput: airPodsInput,
                    defaultOutput: airPodsOutput,
                    availableInputs: [airPodsInput, loopback],
                    prefersBuiltInBluetoothInput: prefers
                )
            },
            availableInputs: { [airPodsInput, loopback] }
        )
        assertEqual(onlyLoopback?.selectedInput, airPodsInput, "virtual loopback never stands in as automatic fallback")
        assertEqual(onlyLoopback?.reason, .noBuiltInFallbackAvailable)
    }

    runSuite("PinnedDictationInputPolicy — never warms up AVAudioEngine on a Bluetooth default input") {
        let btOverridden = DictationInputDeviceSelection(
            defaultInput: airPodsInput,
            selectedInput: macMic,
            defaultOutput: airPodsOutput,
            reason: .preferredBuiltInForBluetoothHeadset
        )
        let btFollowing = DictationInputDeviceSelection(
            defaultInput: airPodsInput,
            selectedInput: airPodsInput,
            defaultOutput: airPodsOutput,
            reason: .defaultIsSafe
        )
        let safeMac = DictationInputDeviceSelection(
            defaultInput: macMic,
            selectedInput: macMic,
            defaultOutput: speakers,
            reason: .defaultIsSafe
        )
        let virtualDefault = DictationInputDeviceSelection(
            defaultInput: loopback,
            selectedInput: loopback,
            defaultOutput: speakers,
            reason: .defaultIsSafe
        )

        assertTrue(PinnedDictationInputPolicy.skipsEngineWarmup(for: nil, afterEngineFallback: false), "unreadable route must skip engine warmup")
        assertTrue(PinnedDictationInputPolicy.skipsEngineWarmup(for: nil, afterEngineFallback: true), "unreadable route must still skip warmup after fallback")
        assertTrue(PinnedDictationInputPolicy.skipsEngineWarmup(for: btOverridden, afterEngineFallback: false), "Bluetooth default must never warm up engine")
        assertTrue(PinnedDictationInputPolicy.skipsEngineWarmup(for: btOverridden, afterEngineFallback: true), "Bluetooth default must never warm up engine even after fallback")
        assertTrue(PinnedDictationInputPolicy.skipsEngineWarmup(for: btFollowing, afterEngineFallback: true), "following a Bluetooth mic must still never idle-warm engine")
        assertTrue(PinnedDictationInputPolicy.engineRecordsBluetoothInput(for: btFollowing), "following Bluetooth records through the engine on keypress")
        assertFalse(PinnedDictationInputPolicy.engineRecordsBluetoothInput(for: btOverridden), "steered Bluetooth records through pinned recorder")

        var warmupState = PinnedDictationWarmupState()
        assertTrue(warmupState.skipsEngineWarmup(for: safeMac), "recorder speed path skips idle engine warmup before fallback")
        assertFalse(warmupState.skipsEngineWarmup(for: virtualDefault), "virtual mic uses the engine so warmup stays enabled")
        warmupState.recordEngineFallback()
        assertFalse(warmupState.skipsEngineWarmup(for: safeMac), "after engine fallback on a safe mic, engine warms again")
        assertTrue(warmupState.skipsEngineWarmup(for: btOverridden), "after engine fallback, Bluetooth default still never warms")
        warmupState.recordRecorderStart()
        assertTrue(warmupState.skipsEngineWarmup(for: safeMac), "a successful recorder start turns idle engine warmup back off")
    }

    runSuite("DictationVoiceProcessingRoutePolicy and DictationInputDeviceBindingPolicy — split Bluetooth and AUHAL settle rules") {
        let splitRoute = DictationInputDeviceSelection(
            defaultInput: macMic,
            selectedInput: macMic,
            defaultOutput: airPodsOutput,
            reason: .defaultIsSafe
        )
        assertEqual(
            DictationVoiceProcessingRoutePolicy.decision(requested: true, selection: splitRoute),
            .deferredForSplitBluetoothOutput,
            "VPIO must defer on split non-Bluetooth mic + Bluetooth output"
        )
        assertFalse(DictationVoiceProcessingRoutePolicy.isRequested(savedPreference: true, callAppRunning: true), "VPIO yields while a call app is running")
        assertTrue(DictationVoiceProcessingRoutePolicy.isRequested(savedPreference: true, callAppRunning: false))

        let invalid = DictationInputDeviceSelection(
            defaultInput: airPodsInput,
            selectedInput: device(0, "Missing", .other),
            defaultOutput: nil,
            reason: .defaultIsSafe
        )
        do {
            _ = try DictationInputDeviceBindingPolicy.requireSelection(invalid)
            assertTrue(false, "device ID 0 must be rejected")
        } catch let error as DictationInputDeviceBindingError {
            assertEqual(error, .selectionUnavailable)
        } catch {
            assertTrue(false, "unexpected error: \(error)")
        }

        var setIDs: [UInt32] = []
        let rebound = try? DictationInputDeviceBindingPolicy.apply(
            selection: splitRoute,
            currentDeviceID: { usbMic.id },
            setDeviceID: { setIDs.append($0) }
        )
        assertEqual(rebound, true, "different currently bound ID must issue a rebind")
        assertEqual(setIDs, [macMic.id])

        let alreadyBound = try? DictationInputDeviceBindingPolicy.apply(
            selection: splitRoute,
            currentDeviceID: { macMic.id },
            setDeviceID: { setIDs.append($0) }
        )
        assertEqual(alreadyBound, false, "already-bound mic should not churn AUHAL")
        assertEqual(setIDs, [macMic.id])

        let btSteered = DictationInputDeviceSelection(
            defaultInput: airPodsInput,
            selectedInput: macMic,
            defaultOutput: airPodsOutput,
            reason: .preferredBuiltInForBluetoothHeadset
        )
        assertEqual(
            DictationInputDeviceBindingPolicy.initialSettleDelay(for: btSteered),
            TranscriptedConstants.audioRecoveryDelay,
            "moving off a Bluetooth default keeps the 300ms settle delay"
        )
        assertEqual(
            DictationInputDeviceBindingPolicy.initialSettleDelay(for: splitRoute),
            0,
            "non-Bluetooth default starts without the Bluetooth settle delay"
        )
    }
}

private func device(
    _ id: UInt32,
    _ name: String,
    _ transport: DictationAudioTransport,
    inputChannels: UInt32 = 1,
    uid: String? = nil
) -> DictationAudioDevice {
    DictationAudioDevice(
        id: id,
        name: name,
        transport: transport,
        inputChannelCount: inputChannels,
        uid: uid
    )
}
