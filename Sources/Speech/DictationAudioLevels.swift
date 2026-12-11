// DictationAudioLevels.swift
// The live dictation meter reading for the Notch island's waveform.
//
// Held by STTRouter as a `let` so ~30 ticks a second never fire the router's
// `objectWillChange`; the overlay subscribes to `readings` directly.

import Combine
import Foundation

@MainActor
final class DictationAudioLevels {
    private let subject = CurrentValueSubject<DictationAudioLevel, Never>(.silent)

    /// Every reading, in order, sent synchronously from `update(_:)` on the
    /// main actor (so a subscriber needs no hop of its own). A new
    /// subscriber gets the current reading first.
    var readings: AnyPublisher<DictationAudioLevel, Never> {
        subject.eraseToAnyPublisher()
    }

    var current: DictationAudioLevel { subject.value }

    func update(_ reading: DictationAudioLevel) {
        subject.send(reading)
    }
}
