// SpeakerEmbedderLoadFailureMemory.swift
// Remembers a voiceprint model that failed to load on this app build and macOS
// version, so the next launch falls back to WeSpeaker and `speakers.sqlite`.
// The key format and lookup are shared with the CLI, which honors app-recorded failures.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

// `@unchecked`: UserDefaults is thread-safe but not marked Sendable; the background
// load records its outcome from the load queue.
struct SpeakerEmbedderLoadFailureMemory: @unchecked Sendable {
    static let defaultsKey = SpeakerVoiceprintSelection.loadFailuresKey

    private let userDefaults: UserDefaults
    /// App build plus macOS version. A failure only counts on the same key.
    let buildKey: String

    init(userDefaults: UserDefaults = .standard, buildKey: String = Self.currentBuildKey()) {
        self.userDefaults = userDefaults
        self.buildKey = buildKey
    }

    static func currentBuildKey(
        bundle: Bundle = .main,
        operatingSystemVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    ) -> String {
        SpeakerVoiceprintSelection.buildKey(
            bundleVersion: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            operatingSystemVersion: operatingSystemVersion
        )
    }

    /// Whether the model with `identifier` failed to load on this build.
    func failedOnThisBuild(_ identifier: String) -> Bool {
        SpeakerVoiceprintSelection.failedOnThisBuild(identifier, recordedFailures: failures, buildKey: buildKey)
    }

    func recordLoadEnded(_ identifier: String, loaded: Bool) {
        var updated = failures
        updated[identifier] = loaded ? nil : buildKey
        if updated.isEmpty {
            userDefaults.removeObject(forKey: Self.defaultsKey)
        } else {
            userDefaults.set(updated, forKey: Self.defaultsKey)
        }
    }

    private var failures: [String: String] {
        userDefaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }
}
