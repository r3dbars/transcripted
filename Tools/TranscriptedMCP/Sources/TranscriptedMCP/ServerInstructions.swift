import Foundation

// MARK: - Server instructions sent on `initialize`
//
// Some hosts show the model only the tool names and these instructions until
// it goes looking, so the key words come first and the text stays under about
// 1,500 characters. Promise only what the tools do.

enum ServerInstructions {
    static let maxCharacters = 1_500

    static let text = """
    Transcripted: the user's own meetings, voice dictation and typed writing, saved on this Mac by the Transcripted app. Read-only except add_dictionary_words. Use it for what the user said, decided, promised or worked on ("what did I tell Dana").
    - Topic: search (questions or key words).
    - Time window: recent_context, or list_meetings / list_dictations / list_writing with date ("today", "last week", "monday", YYYY-MM-DD).
    - Person: who_is finds the meetings with them (then read_meeting), or search with the name in the query; search's speaker keeps only that person's own words; "You" is the user (the mic side).
    - Misheard names or jargon: add_dictionary_words, once the user OKs them (the app asks too).
    Read a capture before quoting; say when you paraphrase.
    "Speaker 2" is an unnamed voice, meaningful only in its meeting. "Quick notes" voice memos are saved as meetings.
    search ranks by meaning plus the query's words when the search model is installed (see status), so a paraphrase works; else by words. match_quality: strong = clear match; weak = partial or loose (see note, missing_terms); none = nothing close. Empty or weak does not prove it was never said: try other words or wider dates.
    JSON times are local, with an offset (2026-11-27T18:23:11-06:00); date is the local day. Raw Markdown keeps file times: meeting turns start with **MM:SS** from the recording's start; day files use local clock headings and UTC "Captured:" lines. status gives today's date, time zone and freshness.
    """
}
