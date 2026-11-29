import Foundation

// MARK: - Server instructions sent on `initialize`
//
// Some hosts show the model only the tool names and these instructions until
// it goes looking, so the key words come first and the text stays under about
// 1,500 characters. Promise only what the tools do.

enum ServerInstructions {
    static let maxCharacters = 1_500

    static let text = """
    Transcripted: the user's own saved meetings, voice dictation and typed writing from the Transcripted Mac app, stored on this Mac. Read-only. Use it for what the user said, decided, promised or worked on: "this morning", "what did I tell Dana".
    - Topic: search (questions or key words).
    - Time window: recent_context, or list_meetings / list_dictations / list_writing with date ("today", "last week", "monday", YYYY-MM-DD).
    - Person: who_is finds the meetings with them (then read_meeting), or search with the name in the query; search's speaker keeps only that person's own words; "You" is the user (the microphone side).
    Read the capture before quoting; say when you paraphrase.
    "Speaker 2" is an unnamed voice, meaningful only in its own meeting. "Quick notes" voice memos are saved as meetings.
    search matches any of the query's content words; items with more of them together, and rarer ones, rank higher. match_quality: strong = top result holds the query's words together; weak = only part found (see missing_terms, note); none = no match. Empty or weak does not prove it was never said: try other words, wider dates or mode "semantic" (meaning search for paraphrases, best-effort).
    JSON times are local, with an offset (2026-11-27T18:23:11-06:00); date is the local day. Raw Markdown keeps file times: meeting turns start with **MM:SS** from the start of the recording; day files use local clock headings and UTC "Captured:" lines. Call status for today's date, time zone and freshness.
    """
}
