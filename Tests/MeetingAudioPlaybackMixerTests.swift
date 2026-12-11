// MeetingAudioPlaybackMixerTests.swift
// Retained meeting-audio playback mixer DSP (gain-and-clamp formula, limiter
// polarity, non-finite safety, quiet mic under loud system, mismatched sample
// rates + tail survival) and transcript row-time playback mapping.

import AVFoundation
import Foundation

@MainActor
func testMeetingAudioPlaybackMixer() async {
    for layout in [(micChannels: 1, micFrames: 12_289, systemFrames: 9_001),
                   (micChannels: 2, micFrames: 9_001, systemFrames: 12_289)] {
        await runSuite("MeetingAudioPlaybackMixer — output matches gain-and-clamp formula bit for bit (\(layout.micChannels)ch mic)") {
            let directory = makeMixerTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15 &+ UInt64(layout.micChannels)
            let microphone = (0..<layout.micChannels).map { _ in deterministicNoise(count: layout.micFrames, seed: &seed) }
            let system = (0..<2).map { _ in deterministicNoise(count: layout.systemFrames, seed: &seed) }
            let micURL = directory.appendingPathComponent("microphone.wav")
            let systemURL = directory.appendingPathComponent("system_audio.wav")
            let playbackURL = directory.appendingPathComponent("playback.wav")
            do {
                try writeMixerWAV(channels: microphone, to: micURL)
                try writeMixerWAV(channels: system, to: systemURL)
                try await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
                    microphoneURL: micURL, systemURL: systemURL, destinationURL: playbackURL, fileManager: .default
                )
                let output = try readMixerWAV(from: playbackURL)
                let frames = max(layout.micFrames, layout.systemFrames)
                assertEqual(output.count, 2, "playback keeps two channels")
                var mismatches = 0
                for channel in 0..<output.count {
                    assertEqual(output[channel].count, frames, "playback spans the longer track")
                    let mic = microphone[min(channel, microphone.count - 1)]
                    for frame in 0..<min(frames, output[channel].count) {
                        let s: Float = frame < system[channel].count ? system[channel][frame] : 0
                        let m: Float = frame < mic.count ? mic[frame] : 0
                        let expected = min(0.98, max(-0.98, (s * 0.95) + (m * 0.90)))
                        if output[channel][frame].bitPattern != expected.bitPattern { mismatches += 1 }
                    }
                }
                assertEqual(mismatches, 0, "every sample matches min(0.98, max(-0.98, s*0.95 + m*0.90))")
            } catch {
                assertTrue(false, "mix fixture failed: \(error)")
            }
        }
    }

    await runSuite("MeetingAudioPlaybackMixer — limits loud audio at both polarities and blocks non-finite samples") {
        let directory = makeMixerTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var microphone: [Float] = (0..<5_001).map { $0 % 16 < 8 ? 0.80 : -0.80 }
        var system: [Float] = (0..<5_001).map { $0 % 16 < 8 ? 0.80 : -0.80 }
        let specials: [Float] = [.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude]
        for (index, value) in specials.enumerated() {
            microphone[index * 901 + 1] = value
            system[index * 911 + 3] = value
        }
        let micURL = directory.appendingPathComponent("microphone.wav")
        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        do {
            try writeMixerWAV(channels: [microphone], to: micURL)
            try writeMixerWAV(channels: [system], to: systemURL)
            try await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
                microphoneURL: micURL, systemURL: systemURL, destinationURL: playbackURL, fileManager: .default
            )
            let samples = try readMixerWAV(from: playbackURL).first ?? []
            assertEqual(samples.count, 5_001, "limiting must retain all frames")
            assertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 0.98 }, "every output sample is finite and within +/-0.98")
            assertTrue(samples.contains { abs($0 - 0.98) < 0.00001 }, "positive overload clamps to +0.98")
            assertTrue(samples.contains { abs($0 + 0.98) < 0.00001 }, "negative overload clamps to -0.98")
        } catch {
            assertTrue(false, "limiter fixture failed: \(error)")
        }
    }

    await runSuite("MeetingAudioPlaybackMixer — preserves quiet mic under louder system audio without mutating inputs") {
        let directory = makeMixerTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let micURL = directory.appendingPathComponent("microphone.wav")
        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        let microphone: [Float] = (0..<4_097).map { $0 % 16 < 8 ? 0.08 : -0.08 }
        do {
            try writeMixerWAV(channels: [Array(repeating: 0.40, count: microphone.count)], to: systemURL)
            try writeMixerWAV(channels: [microphone], to: micURL)
            let originalMic = try Data(contentsOf: micURL)
            let originalSystem = try Data(contentsOf: systemURL)
            try await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
                microphoneURL: micURL, systemURL: systemURL, destinationURL: playbackURL, fileManager: .default
            )
            let samples = try readMixerWAV(from: playbackURL).first ?? []
            assertEqual(samples.count, microphone.count)
            let maxError = zip(samples, microphone).map { abs($0 - (0.40 * 0.95 + $1 * 0.90)) }.max() ?? 1
            assertTrue(maxError < 0.00001, "quiet mic speech under louder system audio must not be gated")
            assertEqual(try Data(contentsOf: micURL), originalMic, "mixing must not rewrite microphone WAV")
            assertEqual(try Data(contentsOf: systemURL), originalSystem, "mixing must not rewrite system WAV")
        } catch {
            assertTrue(false, "quiet-mic fixture failed: \(error)")
        }
    }

    await runSuite("MeetingAudioPlaybackMixer — resamples 16 kHz mono mic into 48 kHz stereo playback and keeps mic tail after system EOF") {
        let directory = makeMixerTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let micURL = directory.appendingPathComponent("microphone.wav")
        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        do {
            try writeMixerWAV(
                channels: [Array(repeating: 0.20, count: 4_096), Array(repeating: -0.30, count: 4_096)],
                to: systemURL,
                sampleRate: 48_000
            )
            try writeMixerWAV(
                channels: [Array(repeating: 0.004, count: 3_072)],
                to: micURL,
                sampleRate: 16_000
            )
            try await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
                microphoneURL: micURL, systemURL: systemURL, destinationURL: playbackURL, fileManager: .default
            )
            let file = try AVAudioFile(forReading: playbackURL)
            assertEqual(file.processingFormat.channelCount, AVAudioChannelCount(2), "stereo system channels preserved")
            assertEqual(file.processingFormat.sampleRate, 48_000, "mic resampled to 48 kHz system rate")
            assertTrue(abs(Int(file.length) - 9_216) <= 32, "longer resampled mic timeline survives")
            let output = try readMixerWAV(from: playbackURL)
            for channel in 0..<2 {
                let systemSample: Float = channel == 0 ? 0.20 : -0.30
                let overlap = output[channel].dropFirst(512).prefix(3_000)
                assertTrue(
                    overlap.allSatisfy { abs($0 - (systemSample * 0.95 + 0.004 * 0.90)) < 0.0001 },
                    "quiet mono mic contributes to both stereo channels"
                )
                let tail = output[channel].dropFirst(5_000).prefix(3_000)
                assertTrue(
                    tail.allSatisfy { abs($0 - 0.004 * 0.90) < 0.0001 },
                    "quiet mic tail survives after system EOF"
                )
            }
        } catch {
            assertTrue(false, "resample fixture failed: \(error)")
        }
    }

    runSuite("MeetingAudioPlayback — transcript row time activates at clicked timestamp and maps row source cleanly") {
        let folder = makeMixerTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let systemURL = folder.appendingPathComponent("system_audio.wav")
        let micURL = folder.appendingPathComponent("microphone.wav")
        let mixURL = folder.appendingPathComponent("playback.m4a")

        let splitAttachment = MeetingAudioAttachment(directoryURL: folder, urls: [systemURL, micURL])
        let micRowChoice = MeetingAudioPlaybackLoadingPolicy.rowChoice(in: splitAttachment, rowSourceStem: "microphone")
        let sysRowChoice = MeetingAudioPlaybackLoadingPolicy.rowChoice(in: splitAttachment, rowSourceStem: "system_audio")
        assertEqual(micRowChoice?.urls, [micURL], "a You row on split audio selects the microphone track")
        assertEqual(sysRowChoice?.urls, [systemURL], "a remote row on split audio selects the system track")

        let mixAttachment = MeetingAudioAttachment(directoryURL: folder, urls: [mixURL, systemURL, micURL])
        let mixRowChoice = MeetingAudioPlaybackLoadingPolicy.rowChoice(in: mixAttachment, rowSourceStem: "microphone")
        assertEqual(mixRowChoice?.urls, [mixURL], "when a playback mix exists, row clicks stay on the mix")

        let playback = MeetingAudioPlayback()
        defer { playback.stop() }
        playback.play(splitAttachment, from: 42, rowSourceStem: "microphone")
        assertTrue(playback.isActive(splitAttachment), "clicked meeting becomes active while opening")
        assertTrue(playback.isLoading, "idle click enters loading state")
        assertTrue(playback.isPlaying, "idle click requests playback")
        assertEqual(playback.currentPlaybackTime(for: splitAttachment), 42, "playhead jumps immediately to clicked row time")

        playback.toggle(splitAttachment)
        assertTrue(playback.isActive(splitAttachment), "toggling while loading keeps the meeting")
        assertTrue(playback.isPaused, "toggling while loading pauses the pending start")
        assertEqual(playback.currentPlaybackTime(for: splitAttachment), 42, "pausing while loading preserves the clicked row time")

        assertEqual(MeetingAudioPlayback.clockText(19.8), "0:19")
        assertEqual(MeetingAudioPlayback.clockText(1_930), "32:10")
        assertEqual(MeetingAudioPlayback.clockText(3_723), "1:02:03")
        assertEqual(MeetingAudioPlayback.clockText(-5), "0:00")
        assertEqual(MeetingAudioPlayback.clockText(.nan), "0:00")
    }
}

private func makeMixerTestDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingAudioPlaybackMixerTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func deterministicNoise(count: Int, seed: inout UInt64) -> [Float] {
    (0..<count).map { _ in
        seed ^= seed << 13
        seed ^= seed >> 7
        seed ^= seed << 17
        return (Float(seed >> 40) / Float(1 << 24) * 2 - 1) * 1.3
    }
}

private func writeMixerWAV(channels: [[Float]], to url: URL, sampleRate: Double = 48_000) throws {
    let frameCount = channels[0].count
    guard let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: AVAudioChannelCount(channels.count),
        interleaved: false
    ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
       let destination = buffer.floatChannelData else {
        throw MeetingAudioStorageError.mixBufferAllocationFailed
    }
    buffer.frameLength = AVAudioFrameCount(frameCount)
    for (channel, samples) in channels.enumerated() {
        for (frame, sample) in samples.enumerated() { destination[channel][frame] = sample }
    }
    let file = try AVAudioFile(
        forWriting: url,
        settings: format.settings,
        commonFormat: format.commonFormat,
        interleaved: format.isInterleaved
    )
    try file.write(from: buffer)
}

private func readMixerWAV(from url: URL) throws -> [[Float]] {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw MeetingAudioStorageError.mixBufferAllocationFailed
    }
    try file.read(into: buffer)
    guard let data = buffer.floatChannelData else { return [] }
    return (0..<Int(buffer.format.channelCount)).map {
        Array(UnsafeBufferPointer(start: data[$0], count: Int(buffer.frameLength)))
    }
}
