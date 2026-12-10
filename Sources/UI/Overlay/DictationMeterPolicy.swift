enum DictationMeterPolicy {
    /// Silent unless listening and recording, otherwise the level and peak
    /// clamped to 0...1.
    static func presentation(
        isListening: Bool,
        sttIsRecording: Bool,
        reading: DictationAudioLevel
    ) -> DictationAudioLevel {
        guard isListening, sttIsRecording else { return .silent }
        return DictationAudioLevel(level: max(0, min(1, reading.level)), peak: max(0, min(1, reading.peak)))
    }
}
