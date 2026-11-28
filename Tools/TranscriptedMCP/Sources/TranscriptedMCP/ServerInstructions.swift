import Foundation

// MARK: - Server instructions sent on `initialize`
//
// Some hosts show the model only the tool names and these instructions until
// it goes looking, so the key words come first and the text stays under about
// 1,500 characters. Promise only what the tools do.

enum ServerInstructions {
    static let maxCharacters = 1_500

    static let text = """
    Transcripted: the user's own saved meetings, voice dictation and typed writing from the Transcripted Mac app, stored on this Mac. Read-only. Use it for what the user said, decided, promised, worked on or dictated: "this morning", "last week", "what did I tell Dana".
    - Topic: search (plain questions or key words).
    - Time window: recent_context, or list_meetings / list_dictations / list_writing with date ("today", "last week", YYYY-MM-DD).
    - Person: who_is, or search with speaker.
    Read the capture (read_meeting, read_dictation, read_writing) before quoting; say when you paraphrase.
    "You" is the user (the microphone side). "Speaker 2" is an unnamed voice, meaningful only inside its own meeting. Short "Quick notes" voice memos are saved as meetings.
    search: match_quality is strong, weak or none; score (0-1) is the share of the query's words found together; loose_matches are related by meaning only. An empty or weak result does not prove it was never said: try other words, wider dates, or mode "semantic".
    JSON times are the user's local time with an offset (2026-11-27T18:23:11-06:00); date is the local day. Raw Markdown keeps file times: [MM:SS] from a meeting's start, local clock headings, UTC "Captured:" lines. Call status for today's date, the time zone and how fresh the library is.
    """
}
