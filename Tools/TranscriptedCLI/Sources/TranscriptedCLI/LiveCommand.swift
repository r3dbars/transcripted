import ArgumentParser
import Foundation
import TranscriptedCaptureKit

struct Live: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "live",
        abstract: "Read a shared meeting's provisional transcript and follow it to the saved meeting.",
        discussion: "Enable Real-time meeting transcription in Settings → Advanced → Meeting recording options and Live Meeting in Agents → What agents can see. Recorded Meetings must be on for live to return the final filename. It does not restrict direct CLI reads of local files."
    )

    @Option(name: .customLong("session-id"), help: "Session ID from a previous live reply.")
    var sessionID: String?

    @Option(name: .long, help: "Cursor from the previous reply for this session.")
    var cursor: String?

    @Flag(name: .long, help: "Output JSON instead of text.")
    var json = false

    func run() throws {
        guard let reader = LiveTranscriptReader.resolve() else {
            throw ValidationError(LiveTranscriptError.disabled.localizedDescription)
        }
        try run(reader: reader, meetingsFolder: CaptureLibraryResolver.resolve().meetingDirs[0])
    }

    func run(reader: LiveTranscriptReader, meetingsFolder: URL) throws {
        let page: LiveTranscriptPage
        do {
            page = try reader.read(meetingsFolder: meetingsFolder, sessionID: sessionID, cursor: cursor)
        } catch let error as LiveTranscriptError {
            throw ValidationError(error.localizedDescription)
        } catch {
            throw ValidationError("Couldn’t read the live transcript.")
        }

        if json {
            print(String(decoding: try JSONEncoder.contextPretty.encode(page), as: UTF8.self))
            return
        }

        print("Session \(page.sessionID) · \(page.status) · updated \(page.updatedAt)")
        print(page.note)
        if let filename = page.finalFilename {
            print("Saved meeting for read-meeting: \(filename)")
            return
        }
        if !page.text.isEmpty { print(page.text) }
        if !page.tentative.isEmpty { print("Tentative: \(page.tentative)") }
        print("Cursor: \(page.cursor)")
        if page.hasMore { print("More available. Continue with --session-id and --cursor.") }
    }
}
