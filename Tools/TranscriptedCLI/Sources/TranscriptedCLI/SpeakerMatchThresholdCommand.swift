#if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
import ArgumentParser
import Foundation
import TranscriptedCaptureKit
import TranscriptedCore

struct SpeakerMatchThreshold: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "speaker-match-threshold",
        abstract: "Show, set or reset the standard cutoff for automatically naming meeting speakers.",
        discussion: """
        A lower cutoff lets more saved voices receive a name automatically and increases the risk of wrong names.
        Existing confirmation and runner-up checks still apply.
        New meeting transcriptions and imports use the saved cutoff.
        With no override, the active model uses its calibrated default (0.946 for the default voiceprint model).
        """
    )

    static let range = SpeakerAutoNamingPreference.allowedRange

    @Argument(help: "A cutoff from \(SpeakerMatchThreshold.range.lowerBound) to \(SpeakerMatchThreshold.range.upperBound), or 'reset' to restore the model default.")
    var cutoff: String?

    func run() throws {
        guard case .location(let location) = CustomDictionaryLocation.resolve() else {
            throw ValidationError("Could not open the app's preferences. For harness runs, set \(CustomDictionaryLocation.domainEnvironmentKey) to a valid test defaults domain.")
        }
        let domain = location.domain
        guard let cutoff else {
            if let saved = SpeakerAutoNamingPreference.cutoff(in: domain) {
                print("Speaker match cutoff: \(saved)")
            } else {
                print("Speaker match cutoff: model default")
            }
            return
        }
        let value: Double?
        if cutoff == "reset" {
            value = nil
        } else if let number = Double(cutoff), Self.range.contains(number) {
            value = number
        } else {
            throw ValidationError("Enter a cutoff from \(Self.range.lowerBound) to \(Self.range.upperBound), or 'reset'.")
        }
        guard SpeakerAutoNamingPreference.save(value, in: domain) else {
            FileHandle.standardError.write(Data("Could not save the speaker match cutoff.\n".utf8))
            throw ExitCode.failure
        }
        if let value {
            print("Speaker match cutoff set to \(value).")
        } else {
            print("Speaker match cutoff restored to the model default.")
        }
    }

    static func savedCutoff() -> Double? {
        guard case .location(let location) = CustomDictionaryLocation.resolve() else { return nil }
        return SpeakerAutoNamingPreference.cutoff(in: location.domain)
    }
}
#endif
