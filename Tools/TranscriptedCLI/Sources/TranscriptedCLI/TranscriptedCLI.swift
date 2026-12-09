import ArgumentParser

@main
struct TranscriptedCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcripted-cli",
        abstract: "Transcripted command-line tools for local transcription, diarization, and local context.",
        version: "0.1.0",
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
        ] + speakerPreferenceCommands
    )

    private static var speakerPreferenceCommands: [ParsableCommand.Type] {
        #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
        [SpeakerMatchThreshold.self]
        #else
        []
        #endif
    }
}
