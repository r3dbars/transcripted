import Foundation

/// English words a `search` query drops before matching: function words,
/// pronouns, auxiliaries, question words, filler, and the verbs and time words
/// a question wraps around its topic ("what did I say yesterday about ...").
///
/// Words that are also names or topics stay out of the list ("next", "June")
/// or are kept by their capitals ("Will", "US", "IT"; see `SearchQuery`).
/// Words of any language that fill a large share of the library are caught at
/// search time instead (`SearchScoring.isCommon`). Checks use the whole word
/// as typed and lowercased, so "can't" is filler while "o'clock" is not.
enum SearchStopWords {
    static func contains(_ word: String) -> Bool {
        words.contains(word)
    }

    /// Month names and abbreviations: a number right after one is a day, not
    /// a search word ("Nov 9").
    static let months: Set<String> = Set([
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
    ]).union(monthAbbreviations)

    /// Dropped even when capitalized: "Nov" is a date, never a name.
    static let monthAbbreviations: Set<String> = ["jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec"]

    /// Elided articles and prepositions written before an apostrophe
    /// ("l'équipe", "dell'anno"); the word after one also counts on its own.
    static let elisions: Set<String> = [
        "l", "d", "j", "m", "n", "s", "t", "c", "qu", "jusqu", "lorsqu", "puisqu",
        "dell", "nell", "all", "dall", "sull", "coll", "un", "quest", "quell",
    ]

    /// Filler that capitals never turn into a name ("OK", "Um", "Nov").
    static let neverNames: Set<String> = Set(["ok", "okay", "oh", "um", "uh", "hi", "hey", "yes", "yeah", "no"]).union(monthAbbreviations)

    private static let words: Set<String> = {
        let groups = [
            // Determiners and pronouns.
            "a an the this that these those some any each every all both either neither no not another other such own same",
            "i me my mine myself we us our ours ourselves you your yours yourself yourselves he him his himself she her",
            "hers herself it its itself they them their theirs themselves one ones someone something anything everything",
            "nothing anyone everyone somebody anybody everybody nobody",
            // Auxiliaries and modals.
            "am is are was were be been being have has had having do does did doing done can could will would shall",
            "should may might must",
            // Contractions, with and without the apostrophe where that is not another word.
            "i'm i've i'd i'll you're you've you'd you'll he's she's it's we're we've we'd we'll they're they've they'd",
            "they'll that's there's here's what's who's where's when's why's how's isn't aren't wasn't weren't hasn't",
            "haven't hadn't doesn't don't didn't won't wouldn't can't couldn't shouldn't mustn't let's y'all ain't",
            "that'll it'll who'd",
            "im ive youre youve youd youll hes shes weve theyre theyve theyd theyll thats theres heres whats whos wheres",
            "whens whys hows isnt arent wasnt werent hasnt havent hadnt doesnt dont didnt wont wouldnt cant cannot",
            "couldnt shouldnt mustnt lets yall aint",
            // Question words.
            "what which who whom whose when where why how whether",
            // Prepositions and conjunctions.
            "about above across after against along among around at before behind below beneath beside between beyond",
            "by down during except for from in inside into like near of off on onto out outside over past since through",
            "throughout to toward towards under until up upon with within without via per vs and/or",
            "and but or nor so yet if then than because while although though unless also as too",
            // Hedges and filler.
            "just really very quite pretty actually basically maybe perhaps probably again ever always still even only",
            "already soon now there here else much many more most less least few lot lots",
            "um uh oh ok okay yeah yes yep hey hi hello gonna wanna gotta kinda sorta thing things stuff kind sort way bit",
            "e.g i.e etc a.m p.m",
            // Verbs a question wraps around its topic.
            "say said says saying tell told telling talk talked talking talks mention mentioned mentions remember",
            "remembered recall recalled know knew think thought mean meant want wanted wants need needed get got getting",
            "go going gone went make made making put let",
            // Time words a question is anchored with (dates belong to the date filter).
            "today yesterday tomorrow tonight recently recent earlier later lately ago last early late",
        ]
        return Set(groups.flatMap { $0.split(separator: " ").map(String.init) }).union(monthAbbreviations)
    }()
}
