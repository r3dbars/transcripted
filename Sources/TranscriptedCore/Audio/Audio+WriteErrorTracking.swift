import Foundation
import QuartzCore
@preconcurrency import AVFoundation
import CoreAudio
import Combine
import Synchronization

// Generation-scoped consecutive write-error counters for the mic and
// system writers.
extension Audio {
    var consecutiveMicWriteErrors: Int {
        get {
            let generation = recordingSessionGeneration
            return writeErrorLock.withLock {
                micWriteErrorsByGeneration[generation] ?? 0
            }
        }
        set {
            let generation = recordingSessionGeneration
            writeErrorLock.withLock {
                micWriteErrorsByGeneration[generation] = newValue
            }
        }
    }
    var consecutiveSystemWriteErrors: Int {
        get {
            let generation = recordingSessionGeneration
            return writeErrorLock.withLock {
                systemWriteErrorsByGeneration[generation] ?? 0
            }
        }
        set {
            let generation = recordingSessionGeneration
            writeErrorLock.withLock {
                systemWriteErrorsByGeneration[generation] = newValue
            }
        }
    }

    func beginWriteErrorTracking(generation: UInt64) {
        writeErrorLock.withLock {
            micWriteErrorsByGeneration[generation] = 0
            systemWriteErrorsByGeneration[generation] = 0
            micWriteFailureHealth = MicWriteFailureHealth(generation: generation)
        }
    }

    /// Clears the previous recording's mic write-failure health before an
    /// attempt has a generation. `start()` calls it before preflight, so a
    /// start that fails validation or mic permission never reports the last
    /// meeting's `mic_write_status`.
    func resetMicWriteFailureHealth() {
        writeErrorLock.withLock {
            micWriteFailureHealth = MicWriteFailureHealth()
        }
    }

    /// The current or last recording's mic write-failure health. Kept after
    /// Stop so the stop telemetry can read it; reset at the next start.
    var micWriteFailureHealthSnapshot: MicWriteFailureHealth {
        writeErrorLock.withLock { micWriteFailureHealth }
    }

    /// Keeps the code of the write failure that hit the consecutive cap.
    /// Called only at the cap, so a short streak that a later write cleared
    /// is never reported as the stop cause. Runs on `micAudioFileQueue`.
    func recordMicWriteCapStatus(_ error: Error, generation: UInt64) {
        let status = MicWriteFailureStatus.code(for: error)
        writeErrorLock.withLock {
            guard micWriteFailureHealth.generation == generation else { return }
            micWriteFailureHealth.capStatus = status
        }
    }

    func recordMicWriteSegmentReopen(generation: UInt64) {
        writeErrorLock.withLock {
            guard micWriteFailureHealth.generation == generation else { return }
            micWriteFailureHealth.segmentReopens += 1
        }
    }

    func endMicWriteErrorTracking(generation: UInt64) {
        writeErrorLock.withLock {
            micWriteErrorsByGeneration.removeValue(forKey: generation)
        }
    }

    func endSystemWriteErrorTracking(generation: UInt64) {
        writeErrorLock.withLock {
            systemWriteErrorsByGeneration.removeValue(forKey: generation)
        }
    }

    func micWriteErrorCount(generation: UInt64) -> Int? {
        writeErrorLock.withLock {
            micWriteErrorsByGeneration[generation]
        }
    }

    func systemWriteErrorCount(generation: UInt64) -> Int? {
        writeErrorLock.withLock {
            systemWriteErrorsByGeneration[generation]
        }
    }

    func recordMicWriteSuccess(generation: UInt64) {
        writeErrorLock.withLock {
            guard micWriteErrorsByGeneration[generation] != nil else { return }
            micWriteErrorsByGeneration[generation] = 0
        }
    }

    func recordSystemWriteSuccess(generation: UInt64) {
        writeErrorLock.withLock {
            guard systemWriteErrorsByGeneration[generation] != nil else { return }
            systemWriteErrorsByGeneration[generation] = 0
        }
    }

    func incrementMicWriteError(generation: UInt64) -> Int? {
        writeErrorLock.withLock {
            guard let count = micWriteErrorsByGeneration[generation] else { return nil }
            let next = count + 1
            micWriteErrorsByGeneration[generation] = next
            return next
        }
    }

    func incrementSystemWriteError(generation: UInt64) -> Int? {
        writeErrorLock.withLock {
            guard let count = systemWriteErrorsByGeneration[generation] else { return nil }
            let next = count + 1
            systemWriteErrorsByGeneration[generation] = next
            return next
        }
    }
}

/// A mic write failure as a telemetry-safe code: error domain family plus
/// numeric code (`osstatus_neg36`, `posix_5`, `cocoa_640`), or `none`. Only
/// codes, never error text, paths, domain names or device names. Format
/// mismatches (`-50`, `'fmt?'`) never get here: `MicWriteFormatPolicy`
/// recovers them before they count toward the cap.
enum MicWriteFailureStatus {
    static let none = "none"

    static func code(for error: Error) -> String {
        let nsError = error as NSError
        let family: String
        switch nsError.domain {
        case NSOSStatusErrorDomain: family = "osstatus"
        case NSPOSIXErrorDomain: family = "posix"
        case NSCocoaErrorDomain: family = "cocoa"
        default: family = "other"
        }
        // `magnitude` is a UInt, so Int.min doesn't trap.
        let code = nsError.code < 0 ? "neg\(nsError.code.magnitude)" : "\(nsError.code)"
        return "\(family)_\(code)"
    }
}

/// Per-recording mic write-failure health, guarded by `Audio.writeErrorLock`.
/// `capStatus` is the code of the failure that made `maxConsecutiveWriteErrors`
/// writes in a row fail (the one behind `stop_cause=mic_write_failed`), or
/// `none` when no streak reached the cap.
struct MicWriteFailureHealth: Equatable {
    var generation: UInt64?
    var segmentReopens = 0
    var capStatus = MicWriteFailureStatus.none
}
