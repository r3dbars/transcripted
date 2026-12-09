import Foundation

/// Elapsed transcript time written the way the app writes it into meeting
/// Markdown, so a search snippet's time can be found in `read_meeting`
/// output: whole seconds, `MM:SS` under an hour and `HH:MM:SS` from one hour
/// on (59:59, 01:00:00, 100:00:00).
enum TranscriptTimestamp {
    static func format(_ seconds: Double) -> String {
        let total = seconds.isFinite && seconds > 0 ? Int(min(seconds, Double(Int32.max))) : 0
        if total >= 3600 {
            return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
