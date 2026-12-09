import ArgumentParser
import Foundation

@main
struct TranscriptedCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcripted-cli",
        abstract: "Transcripted command-line tools for local transcription, diarization, and local context.",
        version: CLIVersion.current,
        subcommands: [
            BuildInfo.self,
            Transcribe.self,
            ImportAudio.self,
            Diarize.self,
            Batch.self,
            ContextRecent.self,
            ContextSearch.self,
            ReadMeeting.self,
            ListDictations.self,
            ReadDictation.self,
            ListWriting.self,
            ReadWriting.self,
            AddDictionaryWords.self,
        ]
    )
}
