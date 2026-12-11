// BluetoothRouteContractTests.swift
//
// AirPods as the default input, checked through a fake input node and a fake
// snapshot graph: dictation binds the chosen mic before any format read, and
// never sizes the tap from a pre-VPIO or unsettled format. Mocked route
// contracts, not hardware proof (`bash check.sh hardware` covers real AirPods).

import AVFoundation
import Foundation

func testBluetoothRouteContract() async {
    runSuite("Bluetooth route contract - the dictation tap reads formats only after voice processing is applied") {
        // Default input is AirPods; voice processing is on. VPIO can swap the
        // graph's formats, so the tap must not be sized from a pre-VPIO read.
        let node = FakeDictationTapNode(
            inputFormat: bluetoothRouteFormat(24_000),
            outputFormat: bluetoothRouteFormat(48_000)
        )
        var timings: [String: Int] = [:]
        let format = try? ParakeetDictationTapPreparation.prepare(
            node, voiceProcessingEnabled: true, isCurrent: { true }, stageTimings: &timings
        )

        assertEqual(format?.sampleRate, 48_000, "a VPIO tap uses the processed output format")
        guard let apply = node.events.firstIndex(of: "apply_vp:true"),
              let firstRead = node.events.firstIndex(where: { $0.hasPrefix("read_") }) else {
            assertTrue(false, "the tap step should apply VPIO and read formats; got \(node.events)")
            return
        }
        assertEqual(node.events.first, "remove_tap", "an old tap is cleared before anything else")
        assertTrue(apply < firstRead, "formats are read after VPIO is applied; got \(node.events)")
        assertTrue(timings["audio_tap_remove_ms"] != nil && timings["audio_voice_processing_apply_ms"] != nil, "stage timings stay reported")
    }

    runSuite("Bluetooth route contract - an unusable live tap format waits for the route to settle") {
        // Mid-switch AirPods can report a 0 Hz input. That must become the
        // recoverable route-settling failure, not a native installTap crash.
        let node = FakeDictationTapNode(
            inputFormat: bluetoothRouteFormat(0),
            outputFormat: bluetoothRouteFormat(48_000)
        )
        var timings: [String: Int] = [:]
        var reason: ParakeetStartRecordingFailureReason?
        do {
            _ = try ParakeetDictationTapPreparation.prepare(
                node, voiceProcessingEnabled: false, isCurrent: { true }, stageTimings: &timings
            )
        } catch {
            reason = ParakeetAudioFormatReadinessPolicy.startFailureReason(for: error as NSError)
        }

        assertEqual(reason, .audioRouteNotSettled, "an unsettled tap format uses the bounded route-settling recovery")
    }

    runSuite("Bluetooth route contract - the input override lands before any format read") {
        // AirPods are the macOS default; dictation pins the MacBook mic on its
        // own AUHAL. Reading a format before that bind can pull the headset
        // into call mode and samples the wrong route.
        let stopped = FakeDictationSnapshotGraph(isRunning: false)
        let reading = ParakeetDictationInputSnapshotRead.read(stopped)

        assertEqual(
            stopped.events,
            ["is_running", "release_vp", "apply_input", "read_output", "read_input", "is_running"],
            "a stopped graph unwraps VPIO, binds the mic, then reads formats"
        )
        assertEqual(reading.selectionApplication, "macbook-mic", "the bind result is carried to the snapshot")
        assertEqual(reading.hwFormat.sampleRate, 48_000, "the hardware format comes from the bound mic")

        let running = FakeDictationSnapshotGraph(isRunning: true)
        _ = ParakeetDictationInputSnapshotRead.read(running)
        assertFalse(running.events.contains("release_vp"), "a running graph keeps its voice-processing state")
        guard let apply = running.events.firstIndex(of: "apply_input"),
              let firstRead = running.events.firstIndex(where: { $0.hasPrefix("read_") }) else {
            assertTrue(false, "running graph should bind and read; got \(running.events)")
            return
        }
        assertTrue(apply < firstRead, "the override still precedes every format read on a running graph")
    }
}

// MARK: - Fakes

private func bluetoothRouteFormat(_ sampleRate: Double) -> AVAudioFormat {
    AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!
}

private final class FakeDictationTapNode: ParakeetDictationTapInputNode {
    private(set) var events: [String] = []
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private var voiceProcessing = false

    init(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) {
        input = inputFormat
        output = outputFormat
    }

    func removeInputTap() { events.append("remove_tap") }

    func applyVoiceProcessingPreference(_ enabled: Bool) -> Bool {
        events.append("apply_vp:\(enabled)")
        voiceProcessing = enabled
        return true
    }

    var liveInputFormat: AVAudioFormat { events.append("read_input"); return input }
    var liveOutputFormat: AVAudioFormat { events.append("read_output"); return output }
    var isVoiceProcessingActive: Bool { events.append("read_vp"); return voiceProcessing }
}

private final class FakeDictationSnapshotGraph: ParakeetDictationInputSnapshotGraph {
    private(set) var events: [String] = []
    private let running: Bool

    init(isRunning: Bool) { running = isRunning }

    var isGraphRunning: Bool { events.append("is_running"); return running }
    func releaseVoiceProcessing() { events.append("release_vp") }
    func applySelectedInputDevice() -> String { events.append("apply_input"); return "macbook-mic" }
    var outputFormatSummary: ParakeetAudioFormatSummary {
        events.append("read_output")
        return ParakeetAudioFormatSummary(sampleRate: 48_000, channelCount: 1)
    }
    var inputFormatSummary: ParakeetAudioFormatSummary {
        events.append("read_input")
        return ParakeetAudioFormatSummary(sampleRate: 48_000, channelCount: 1)
    }
}
