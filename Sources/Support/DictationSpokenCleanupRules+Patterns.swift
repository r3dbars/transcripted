import Foundation

extension DictationSpokenCleanupRules {
    // MARK: - Language gate word list

    /// Common English words that are rare as whole words in the other languages Parakeet transcribes.
    /// Words that are ordinary in Spanish, Portuguese, Italian, Polish, French, German or Dutch
    /// ("a", "i", "in", "is", "on", "me", "do", "to", "we", "of", "be", "or", "if", "so", "was",
    /// "will", "has", "want", "but", "see", "her", "my", "hey", "okay") aren't markers.
    static let englishMarkers: Set<String> = [
        "the", "and", "you", "that", "this", "with", "it", "it's", "i'm", "i'll", "i've", "don't", "can", "can't",
        "would", "should", "could", "just", "what", "how", "why", "when", "there", "about", "your", "they",
        "are", "were", "have", "not", "get", "need", "make", "let's", "like", "think",
        "know", "thanks", "thank", "yeah", "please", "that's", "there's", "we're", "you're",
        "going", "really", "something", "because", "right", "look", "our", "from", "which", "their", "did",
        "they're", "these", "those", "wanna", "gonna", "help", "little", "than", "then", "some", "here",
        "where", "who", "doing", "been", "him", "his"
    ]

    // MARK: - Character sets & Word lists

    static let questionTrimCharacters = CharacterSet(charactersIn: ",;:\"”“()")
    static let codeLikeCharacters = CharacterSet(charactersIn: "`#[]{}<>|\\/@:_")
    static let repeatTrimCharacters = CharacterSet(charactersIn: ",.!?;:\"”)")
    static let sentenceBoundaryCharacters = CharacterSet(charactersIn: ".!?\n")
    static let edgePunctuationCharacters = CharacterSet(charactersIn: ",.!?;:\"”“()[]")

    /// "like" stays after these: verbs of seeming, "something like", "I like", "would like",
    /// "might like", "was like" (quoting), "a like button", adverbs ("always like", "still like").
    /// "to" and "it's" are handled contextually in `shouldKeepLike` so "want to like the design"
    /// and "it's like a notebook" stay while "want to like rebuild it" and "it's like the best" drop.
    static let likeKeepBefore = alternation("""
        everything everybody something anything somebody everyone someone anybody feeling sounded nothing \
        looking exactly doesn't people smells looked really they'd anyone nobody tastes what's acting things \
        person sounds seemed didn't liked sound stuff likes you'd don't taste users thing would types looks \
        whats seems sorta feels tools being they acts kind felt much type also apps less does feel ones look \
        what just seem else more sort been we'd she lot not i'd one act who you we he i u was were might may \
        won't wouldn't will shall must a an kinda be it still even only never always can't she's he's that's \
        there's all both worked works built behaves behaving treat treated
        """)
    /// Words ending in "s" that aren't plural nouns or verbs. After any other "-s" word ("customers like",
    /// "looks like", "says like") "like" is kept; in real dictation that "like" is filler only a third of the time.
    static let notPlural = alternation("""
        is this was as its yes does has his us thus plus perhaps always sometimes less unless across towards \
        basically seriously obviously previous various guess process access whereas
        """)
    /// "like" stays before these ("like that", "like to", "like it", "like, hey").
    static let likeKeepAfter = alternation("""
        something anything magic those these crazy okay hell yeah this shit them that her new him hey for \
        and wow or ok oh yo me so it to us
        """)
    /// After "to like" (without commas), these introduce an object ("want to like the new design"),
    /// whereas a bare verb ("want to like rebuild it") means "like" is filler.
    static let toLikeKeepAfter: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "his", "her", "its", "you", "someone", "somebody",
        "anyone", "anybody", "everyone", "everybody", "everything", "nobody", "nothing", "people", "folks",
        "what", "how", "where", "who", "all", "both", "each", "every", "some", "any", "many", "much", "more",
        "most", "no", "other", "another", "such"
    ]
    /// After "it's like" (without commas), these introduce a simile ("it's like a search engine"),
    /// while "it's like the best one" or "it's like way too slow" drops filler "like".
    static let itsLikeKeepAfter: Set<String> = [
        "a", "an", "my", "your", "our", "their", "his", "her", "its", "someone", "somebody",
        "anyone", "anybody", "everyone", "everybody", "nobody", "nothing"
    ]
    /// Common words ending in "ing" that are NOT gerunds (e.g., "want to like bring it").
    static let nonGerundIngWords: Set<String> = [
        "bring", "sing", "ring", "swing", "spring", "cling", "fling", "sling", "sting", "wring",
        "string", "king", "wing", "thing"
    ]
    static let approximateNumbers = alternation("""
        one two three four five six seven eight nine ten twenty thirty forty fifty hundred half
        """)
    static let subjects = alternation("i you we they he she people who users u i'd would")
    /// "you know" stays after these ("do you know", "if you know", "since you know the code").
    static let youKnowKeepBefore = alternation("""
        probably whether already letting doesn't really should didn't never don't y'all might could would \
        what they will both dont even lets does all who you may let did can how now as if do ya we to i \
        since think because bet hope guess assume sure that someone anyone everyone people person nobody \
        once when unless until before after while where
        """)
    /// "you know" stays before these ("you know what", "you know how", "you know it").
    static let youKnowKeepAfter = alternation("""
        everything something anything whether nothing exactly better those which where their these about \
        what some your more when much this each them that who her any you too why him our how his if me it us my
        """)
    /// Real one- and two-letter words and common tech abbreviations, never treated as a cut-off start.
    static let realShortWords = alternation("""
        be as if do me an hi id uh he it am on is up um pr no or ok of oh go so ux at by we to us in ui my ai a i \
        ex al ed ma pa ya ye yo ah eh hm mm ad ax em en er es et ow vs ms sh rm co pi js ts py db ci cd os io ip \
        qa ls cp mv
        """)
    /// Single letters preceded by these words are identifiers/grades/keys ("type c cable", "press q quickly",
    /// "write a c compiler"), never a cut-off stutter.
    static let singleLetterKeepBefore: Set<String> = [
        "type", "vitamin", "plan", "option", "grade", "press", "hit", "key", "letter", "section", "part",
        "phase", "class", "level", "tier", "stage", "column", "row", "axis", "point", "node", "line",
        "a", "an", "the", "for", "in", "of", "with", "when", "use", "check", "run", "at", "by", "about",
        "has", "have", "takes", "take", "give", "given", "where", "plus", "minus", "times", "over", "under",
        "per", "every", "each", "all", "both", "set", "let", "var", "const", "int", "float", "double", "char",
        "size", "count", "length", "index", "version", "model", "series", "format", "code", "mode", "flag",
        "switch", "port", "pin", "drive", "disk", "slot", "track", "channel", "band", "block", "group",
        "list", "array", "matrix", "vector", "graph", "tree", "table", "command", "ctrl", "cmd", "alt",
        "shift", "meta", "control", "escape"
    ]
    static let mathVariableLetters: Set<String> = ["n", "k", "x", "y", "z"]
    /// Words people repeat on purpose ("that that", "had had", "no no", "in in" after a verb).
    static let intentionalRepeats = alternation(intentionalRepeatWords.sorted().joined(separator: " "))
    static let intentionalRepeatWords: Set<String> = Set("""
        please really again okay many long yeah over more very that much far yes hey off out bye had too \
        no ok go so ha on is in up down do did
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// Number words are never collapsed ("seven seven three") and never cut by the repeat rules.
    static let numberTokens = alternation("""
        zero oh one two three four five six seven eight nine ten eleven twelve twenty thirty forty fifty sixty \
        seventy eighty ninety hundred thousand million dot point
        """)

    /// Lowercase spoken forms only, so casing the speaker or a dictionary entry chose is left alone.
    static let compounds: [String: String] = [
        "code base": "codebase", "wait list": "waitlist", "local host": "localhost",
        "mac os": "macOS", "chat gpt": "ChatGPT", "web site": "website", "you tube": "YouTube",
        "git hub": "GitHub", "open ai": "OpenAI", "type script": "TypeScript", "java script": "JavaScript",
        "air pods": "AirPods", "x code": "Xcode", "work flow": "workflow", "end point": "endpoint",
        "data base": "database", "e mail": "email", "i phone": "iPhone", "i pad": "iPad",
        "i cloud": "iCloud", "web gpu": "WebGPU", "swift ui": "SwiftUI",
        "front end": "frontend", "back end": "backend", "drop down": "dropdown", "auto complete": "autocomplete"
    ]

    /// "drop down" after a determiner names the control ("the drop down to the left").
    static let dropDownNounBefore: Set<String> = [
        "a", "an", "the", "this", "that", "each", "every", "my", "your", "our", "their", "its",
        "his", "her", "which", "any", "another", "new",
    ]
    /// Otherwise it's the verb after a subject, modal or "to", or before a preposition or amount.
    static let dropDownVerbBefore: Set<String> = [
        "to", "will", "would", "should", "can", "could", "might", "must", "may", "please", "let's",
        "i", "we", "you", "they", "he", "she", "it", "don't", "didn't", "won't", "can't", "just", "then",
        "also", "could've", "should've", "gonna", "wanna",
    ]
    static let dropDownVerbAfter: Set<String> = [
        "to", "into", "onto", "from", "below", "under", "by", "a", "an", "the", "one", "two", "three",
        "some", "several", "another", "further", "lower", "low", "through", "out", "off", "in", "on",
        "over", "at", "when", "if", "so", "then", "again", "now", "later", "after", "before",
    ]

    /// Product names and acronyms that are never ordinary lowercase English words.
    static let brands: [String: String] = {
        let words = """
            Google Microsoft Amazon Facebook Instagram YouTube iPhone iPad iOS macOS MacBook AirPods GitHub \
            ChatGPT OpenAI Anthropic Claude Gemini Gmail Figma LinkedIn TikTok Reddit WhatsApp Netflix \
            Spotify Android Linux JavaScript TypeScript Python SwiftUI WebGPU Xcode API APIs URL URLs UI UX AI \
            PR PRs PDF PDFs CSS HTML JSON SQL CLI SDK SDKs LLM LLMs MCP MCPs iCloud FaceTime Firefox Monday \
            Tuesday Wednesday Thursday Friday Saturday Sunday January February April June July September October \
            November December English Spanish Wi-Fi Bluetooth Siri TestFlight GPU CPU iMessage
            """
        var map: [String: String] = [:]
        for word in words.split(whereSeparator: \.isWhitespace) {
            map[word.lowercased()] = String(word)
        }
        return map
    }()

    static let numberWords: [String: String] = [
        "zero": "0", "oh": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12"
    ]
    static let singleDigitTokens: Set<String> = [
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"
    ]
    static let versionPrefixes: Set<String> = [
        "version", "v", "release", "build", "ios", "macos", "python", "swift", "node", "react",
        "gpt", "claude", "gemini", "gemma", "llama", "qwen"
    ]
    static let versionTrailingCountNouns: Set<String> = [
        "more", "time", "times", "week", "weeks", "day", "days", "hour", "hours", "minute", "minutes",
        "second", "seconds", "inch", "inches", "foot", "feet", "percent", "people", "things", "items",
        "ways", "other", "another", "wait"
    ]

    static let heyKeepBefore: Set<String> = [
        "there", "guys", "everyone", "folks", "all", "team", "man", "dude", "y'all", "yall",
        "buddy", "friend", "friends", "gang", "people"
    ]
    static let ohKeepBefore: Set<String> = [
        "my", "no", "god", "man", "boy", "well", "wow", "dear", "gosh", "goodness"
    ]
    static let butNoCommaBefore: Set<String> = [
        "and", "or", "not", "nothing", "anything", "all", "everything", "everyone", "everybody",
        "anyone", "anybody", "nobody", "last", "like", "just", "no", "none", "else"
    ]

    static let leadingDiscourseWords: Set<String> = [
        "yeah", "and", "so", "but", "also", "okay", "ok", "hey", "like", "then", "or", "alright", "oh",
        "well", "now", "actually", "just", "wait"
    ]

    // MARK: - Patterns

    static let abbreviations = #"i\.e|e\.g|etc|vs|mr|mrs|ms|dr|st|approx|cf|a\.m|p\.m|u\.s|u\.k"#
    /// Letters, digits and apostrophes make a word.
    static let word = #"[\p{L}\p{N}'’]+"#
    /// A word ends at whitespace or the end of the text, optionally after closing punctuation.
    /// "api.example.com", "config.json" and "github.com/x" therefore never count as the word before the dot.
    static let end = #"(?=[,.!?;:"”)\]]*(?:\s|$))"#
    /// A word that isn't a number: digits, number words and "dot"/"point" never repeat-collapse.
    static let wordNotNumber = #"(?!(?:\#(numberTokens))\#(end))(?!\p{N})\#(word)"#
    /// Repeats only start at a sentence start, a lowercase word or "I", so "Bora Bora" and
    /// "May may" (a name, then the verb) stay.
    static let repeatStart =
        #"(?<!\S)(?:(?=(?-i:\p{Ll}|I[\s'’]))|(?:(?<=^)|(?<=[.!?]\s))(?=(?:\#(sentenceStartRepeats))\#(end)))"#
    /// At a sentence start a capital is normal, so a repeat may start capitalized there, but only with
    /// a function word ("Can you can you…", "The the…"); "Duran Duran" and "Thank you thank you" stay.
    static let sentenceStartRepeats = alternation("""
        can could would should the a an we you it it's what how why is are do does this my our let's i i'm
        """)

    /// "re rebuild", "t take": a lowercase one- or two-letter start of the next lowercase word.
    /// Capitals ("vitamin D", "Plan B", "Al also") are never touched.
    static let fragmentRegex = regex(
        #"(?<!\S)(?!(?:\#(realShortWords))\#(end))([a-z]{1,2}) (?=\1[a-z]{2,}\#(end))"#,
        caseInsensitive: false
    )
    /// "can you can you open": a two- to four-word phrase said twice in a row with nothing between.
    /// Never three times ("way way way"), never across punctuation.
    static let repeatRegex = regex(
        #"\#(repeatStart)((?:\#(wordNotNumber) ){1,3}\#(wordNotNumber)) (?=\1\#(end)(?! \1\#(end)))"#
    )
    /// A single word said twice ("the the"), but not "that that", "had had" or "way way way".
    static let repeatedWordRegex = regex(
        #"\#(repeatStart)(?!(?:\#(intentionalRepeats))\#(end))(\#(wordNotNumber)) (?=\1\#(end)(?! \1\#(end)))"#
    )
    /// Filler "like". Kept after verbs of seeming, subjects and modals; before that/this/to/it, a number,
    /// or a capitalized name ("languages like Python", "like Bob did"). ", like, " closes up to one space.
    static let likeRegex = regex(
        #"(?:(?<=[\p{L}\p{N}])(?<!\b(?:\#(likeKeepBefore)))(?<!\b(?!(?:\#(notPlural))\b)[\p{L}]{1,30}s),[ \t](?=like,)|(?<!\S))"#
            + #"(?=like\#(end))(?<!\b(?:\#(likeKeepBefore))[ \t])(?<!\b(?:\#(likeKeepBefore)),[ \t])"#
            + #"(?<!\b(?!(?:\#(notPlural))\b)[\p{L}]{1,30}s,[ \t])"#
            + #"(?<!\b(?:\#(subjects)) (?:kinda|sorta|really|actually|just|do) )(?<!\b(?:kind|sort) of )"#
            + #"(?<!\b(?!(?:\#(notPlural))[ ])[\p{L}]{1,30}s )"#
            + #"like(?![.!?])(?!,? (?:\#(likeKeepAfter))\#(end))(?!,? (?-i:(?!I[\s'’])\p{Lu}))"#
            + #"(?!,? (?:[\d$£€]|(?:\#(approximateNumbers))\#(end)|a (?:hundred|couple|few)\#(end)))(?!,?\s*$),?[ \t]?"#
    )
    /// Filler "you know". Kept after do/if/let/since/think and before what/how/it or a name.
    static let youKnowRegex = regex(
        #"(?:(?<=[\p{L}\p{N}])(?<!\b(?:\#(youKnowKeepBefore))),[ \t](?=you know,)|(?<!\S))(?=you know\#(end))"#
            + #"(?<!\b(?:\#(youKnowKeepBefore))[ \t])(?<!\b(?:\#(youKnowKeepBefore)),[ \t])"#
            + #"you know(?![.!?])(?!,? (?:\#(youKnowKeepAfter))\#(end))(?!,? (?-i:(?!I[\s'’])\p{Lu}))(?!,?\s*$),?[ \t]?"#
    )
    /// ", you know." at the end of a sentence.
    static let youKnowAtEndRegex = regex(
        #"(?<=[\p{L}\p{N}])(?<!\b(?:\#(youKnowKeepBefore))),? you know([.!?])(?=\s|$)"#
    )
    /// Hedges used as filler before an action ("I want you to essentially rebuild it", "Basically, …").
    static let hedgeRegex = regex(
        #"(?:(?<=^)|(?<=[.!?] )|(?<=\b(?:to|you|i|we|they|can|could|would|should|will|just|and|but) ))"#
            + #"(?:essentially|basically),? (?=\p{L})"#
    )
    /// "five dot five" → 5.5, "three point one four" → 3.14, "one dot one dot seven zero" → 1.1.70.
    static let versionRegex = regex(
        #"(?<!\S)(?:\#(numberPart))(?: (?:dot|point) (?:\#(numberPart))(?: (?:\#(numberDigit)))?)+\#(end)"#
    )
    static let versionSeparatorRegex = regex(#" (?:dot|point) "#)
    static let numberDigit = "zero|one|two|three|four|five|six|seven|eight|nine"
    static let numberPart = #"\d+|zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|oh"#
    static let compoundRegex = regex(
        #"(?<!\S)(?:\#(alternation(compounds.keys.joined(separator: "\n"), separator: "\n")))\#(end)"#,
        caseInsensitive: false
    )
    static let brandRegex = regex(
        #"(?<!\S)(?:\#(alternation(brands.keys.joined(separator: "\n"), separator: "\n")))\#(end)"#,
        caseInsensitive: false
    )
    /// Lowercase "i'm", "i'd", "i'll", "i've". A bare "i" is left alone; in code it's a loop variable.
    static let pronounContractionRegex = regex(#"(?<!\S)i(?=['’](?:m|d|ll|ve)\#(end))"#, caseInsensitive: false)
    /// "Yeah I think" → "Yeah, I think" at a sentence start, when at least two more words follow.
    static let openerCommaRegex = regex(
        #"(?:(?<=^)|(?<=[.!?] ))(yeah|yep|okay|alright|hey|oh|hmm)(?= (?!(?:so|and|but|yeah|okay)\#(end))\#(word),? \#(word))"#
    )
    /// "Also we should…" → "Also, we should…", only before a subject, "let's" or "can".
    static let softOpenerCommaRegex = regex(
        #"(?:(?<=^)|(?<=[.!?] ))(also|actually|honestly|anyway|great|perfect|awesome|well|no)"#
            + #"(?= (?:i|you|we|they|he|she|let's|can)\#(end) \#(word))"#
    )
    /// "Can you merge it please." → "Can you merge it, please.", skipping "hard to please" / "what you please".
    static let trailingPleaseCommaRegex = regex(
        #"(?<=[\p{L}\p{N}])(?<!\b(?:even|as))(?=(?:(?<!\b(?:to|you)) please| though)(?:[.!?]|\s*$))"#
    )
    static let midSentenceButRegex = regex(#"(?<=[\p{L}\p{N}]) (?=but\#(end))"#, caseInsensitive: false)
    static let doubleCommaRegex = regex(#",\s*,"#)
    static let commaBeforeStopRegex = regex(#",(?=[.!?])"#)
    static let spaceBeforePunctuationRegex = regex(#"[ \t]+(?=[,.!?;:])"#)
    static let spaceBeforeNewlineRegex = regex(#"[ \t]+(?=\n)"#)
    static let repeatedSpaceRegex = regex(#"[ \t]{2,}"#)
    static let leadingCommaRegex = regex(#"^[\s,]+"#)

    static let questionStarts: [NSRegularExpression] = [
        #"^(can|could|would|will|should|shall) (you|we|i|they|he|she|it|this|that|there|someone|anyone|u)\b"#,
        #"^may (i|we)\b"#,
        #"^do (you|we|i|they|u|y'all|people|users)\b"#,
        #"^(does|did) (it|this|that|he|she|anyone|someone|you|we|i|they|everything|anything)\b"#,
        #"^(is|are|was|were) (you|we|it|this|that|there|they|he|she|these|those)\b(?! (is|are|was)\b)"#,
        #"^(have|has) (you|we|they|it|anyone|this)\b"#,
        #"^am i\b"#,
        #"^(isn't|aren't|wasn't|don't|doesn't|didn't|won't|wouldn't|can't|couldn't|shouldn't|haven't|hasn't) (you|we|i|it|they|this|that|there)\b"#,
        #"^(what's|how's|where's|who's|why's|what're|how're|how come|why)\b(?! (i|we|you|they|he|she|it|the|this|that|my|our|your) (want|need|think|said|mean|like|did)\b)"#,
        #"^(what|how|why|where|when|who|which) (do|does|did|is|are|was|were|can|could|would|should|will|have|has|about|if|else|happens|happened|kind of|sort of|much|many|long|often)\b"#,
        #"^(any|got) (ideas|thoughts|questions)\b"#
    ].compactMap { regex($0) }
    /// Statements that open with question words: embedded clauses, clefts, and inverted conditionals.
    static let nonQuestionStatements: [NSRegularExpression] = [
        #"^(what|how|why|where|when|who|which) (i|we|you|they|he|she|it|the|this|that|my|our|your)\b(?! (do|does|did|is|are|was|were|can|could|would|should|will|think|thought)\b)"#,
        #"^what (?:happens|happened)(?: \S+){0,3} (?:is|was)\b"#,
        #"^(?:what's|what (?:is|was)) (?:actually |really |most |more |also )?[a-z]+ (?:is|was)\b"#,
        #"^(?:what's|what (?:is|was)) (?:actually |really |most |more |also )?(?:important|interesting|weird|funny|nice|great|cool|crazy|tricky|hard|clear|key|next|left|missing|needed|happening|going on|wrong|different|better|worse|new|true|wild|annoying|frustrating|helpful|useful|surprising|confusing|concerning|notable)(?: \S+){0,3} (?:is|was)\b"#,
        #"^how (?:long|much|many|often) (?!(?:do|does|did|is|are|was|were|will|would|can|could|should|have|has)\b)(?:\S+ ){1,5}(?:depends|matters|varies|takes|costs|changes)\b"#,
        #"^should (?:you|anyone|someone) (?:need|want|wish|decide|choose|encounter|require|prefer|happen|ever)\b"#,
        #"^should (?:you|anyone|someone) have (?:any|a|further|more|additional|trouble|issues|questions|problems)\b"#
    ].compactMap { regex($0) }
    static let invertedConditionalWithCommaRegex = regex(
        #"^should (?:you|anyone|someone|they|it|this|that) [^,]+, (?:let|please|feel|reach|contact|send|call|email|ping|just|we|i|it|the|don't|do not|make sure)\b"#
    )
    /// A sentence ends at . ! or ? followed by whitespace or the end, or at a line break,
    /// except after common abbreviations ("e.g.", "p.m.", "Dr.") followed by more text on the line,
    /// so "5.5", "example.com", and "Dr. Smith" stay inside one sentence.
    static let sentenceRegex = regex(
        #"(?:[^.!?\n]|[.!?](?=[^\s.!?])|(?<=\b(?:\#(abbreviations)))\.(?=[ \t]+\S))+[.!?]*"#
    )
    static let abbreviationEndRegex = regex(#"(?i:\b(?:\#(abbreviations)))\.$"#)
    static let sentenceStartRegex = regex(
        #"(?:(?<=^)|(?<=[.!?]\s{1,3}))(?<!(?i:\b(?:\#(abbreviations)))\.\s)(\p{Ll})(\S*)"#,
        caseInsensitive: false
    )

    // MARK: - Regex helpers

    /// Longest-first alternation of the words; any word with an apostrophe also matches the curly one.
    static func alternation(_ words: String, separator: Character = " ") -> String {
        let items = words.split(whereSeparator: { $0 == separator || $0.isNewline || (separator == " " && $0.isWhitespace) })
            .map(String.init)
        let withCurly = items + items.filter { $0.contains("'") }.map { $0.replacingOccurrences(of: "'", with: "’") }
        return withCurly
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .sorted { $0.count > $1.count }
            .joined(separator: "|")
    }

    static func regex(_ pattern: String, caseInsensitive: Bool = true) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    static func replace(
        _ regex: NSRegularExpression?,
        in text: String,
        removed: inout Int,
        transform: (Match, inout Int) -> String
    ) -> String {
        var removedHere = 0
        let output = replaceMatches(regex, in: text) { transform($0, &removedHere) }
        removed += removedHere
        return output
    }

    static func substitute(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    static func replaceMatches(
        _ regex: NSRegularExpression?,
        in text: String,
        transform: (Match) -> String
    ) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var output = ""
        output.reserveCapacity(text.utf8.count)
        let utf16 = text.utf16
        var cursorUTF16 = utf16.startIndex
        var cursorOffset = 0
        for result in matches {
            let startOffset = result.range.location
            let endOffset = startOffset + result.range.length
            guard startOffset >= cursorOffset, endOffset <= ns.length else { continue }
            let startUTF16 = utf16.index(cursorUTF16, offsetBy: startOffset - cursorOffset)
            let endUTF16 = utf16.index(startUTF16, offsetBy: result.range.length)
            if let cursorIndex = String.Index(cursorUTF16, within: text),
               let startIndex = String.Index(startUTF16, within: text) {
                output += text[cursorIndex..<startIndex]
            } else {
                output += ns.substring(with: NSRange(location: cursorOffset, length: startOffset - cursorOffset))
            }
            output += transform(Match(result: result, ns: ns))
            cursorUTF16 = endUTF16
            cursorOffset = endOffset
        }
        if let cursorIndex = String.Index(cursorUTF16, within: text) {
            output += text[cursorIndex...]
        } else {
            output += ns.substring(from: cursorOffset)
        }
        return output
    }

    struct Match {
        let result: NSTextCheckingResult
        let ns: NSString

        /// True when the doubled phrase at this match is part of a run of three or more copies,
        /// counting copies before the match and after it within the same sentence, using a bounded
        /// character window so long inputs stay O(N).
        func isInsideLongerRun(wordCount n: Int) -> Bool {
            let location = result.range.location
            let windowBefore = max(160, 2 * n * 40)
            let windowAfter = max(320, 4 * n * 40)

            var beforeStart = max(0, location - windowBefore)
            if beforeStart > 0 && beforeStart < ns.length {
                beforeStart = ns.rangeOfComposedCharacterSequence(at: beforeStart).location
            }
            var afterEnd = min(ns.length, location + windowAfter)
            if afterEnd > location && afterEnd < ns.length {
                afterEnd = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: afterEnd - 1))
            }

            let rawBefore = ns.substring(with: NSRange(location: beforeStart, length: location - beforeStart))
            let beforeInSentence: String
            if let boundaryRange = rawBefore.rangeOfCharacter(from: sentenceBoundaryCharacters, options: .backwards) {
                beforeInSentence = String(rawBefore[boundaryRange.upperBound...])
            } else {
                beforeInSentence = rawBefore
            }

            let rawAfter = ns.substring(with: NSRange(location: location, length: afterEnd - location))
            let afterInSentence: String
            if let boundaryRange = rawAfter.rangeOfCharacter(from: sentenceBoundaryCharacters) {
                afterInSentence = String(rawAfter[..<boundaryRange.lowerBound])
            } else {
                afterInSentence = rawAfter
            }

            func words(_ string: String) -> [String] {
                string.split(whereSeparator: \.isWhitespace).map {
                    $0.lowercased().trimmingCharacters(in: repeatTrimCharacters)
                }.filter { !$0.isEmpty }
            }
            let before = Array(words(beforeInSentence).suffix(2 * n))
            let after = Array(words(afterInSentence).prefix(4 * n))
            let all = before + after
            var left = before.count
            while left > 0, left - 1 + n < all.count, all[left - 1] == all[left - 1 + n] { left -= 1 }
            var right = before.count + 2 * n
            while right < all.count, all[right] == all[right - n] { right += 1 }
            return right - left >= 3 * n
        }

        func isAtSentenceStart() -> Bool {
            var pos = result.range.location
            while pos > 0 {
                let codeUnit = ns.character(at: pos - 1)
                if codeUnit == 0x20 || codeUnit == 0x09 {
                    pos -= 1
                    continue
                }
                // '.', '!', '?', '\n', '\r'
                return codeUnit == 0x2E || codeUnit == 0x21 || codeUnit == 0x3F
                    || codeUnit == 0x0A || codeUnit == 0x0D
            }
            return true
        }

        func previousWord() -> String {
            let location = result.range.location
            guard location > 0 else { return "" }
            var start = max(0, location - 64)
            if start > 0 && start < ns.length {
                start = ns.rangeOfComposedCharacterSequence(at: start).location
            }
            let slice = ns.substring(with: NSRange(location: start, length: location - start))
            guard let last = slice.split(whereSeparator: \.isWhitespace).last else { return "" }
            return String(last)
                .lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: edgePunctuationCharacters)
        }

        func nextWordRaw() -> String {
            let upper = result.range.upperBound
            guard upper < ns.length else { return "" }
            var end = min(ns.length, upper + 64)
            if end < ns.length && end > upper {
                end = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: end - 1))
            }
            let slice = ns.substring(with: NSRange(location: upper, length: end - upper))
            guard let first = slice.split(whereSeparator: \.isWhitespace).first else { return "" }
            return String(first).trimmingCharacters(in: edgePunctuationCharacters)
        }

        func nextWord() -> String {
            nextWordRaw().lowercased().replacingOccurrences(of: "’", with: "'")
        }

        func nextWords(count: Int) -> [String] {
            let upper = result.range.upperBound
            guard upper < ns.length else { return [] }
            var end = min(ns.length, upper + count * 32)
            if end < ns.length && end > upper {
                end = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: end - 1))
            }
            let slice = ns.substring(with: NSRange(location: upper, length: end - upper))
            return slice.split(whereSeparator: \.isWhitespace)
                .prefix(count)
                .map {
                    String($0)
                        .lowercased()
                        .replacingOccurrences(of: "’", with: "'")
                        .trimmingCharacters(in: edgePunctuationCharacters)
                }
        }

        func tokenAtMatch() -> String {
            let start = result.range.location
            var end = min(ns.length, start + 64)
            if end < ns.length && end > start {
                end = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: end - 1))
            }
            let slice = ns.substring(with: NSRange(location: start, length: end - start))
            guard let first = slice.split(whereSeparator: \.isWhitespace).first else { return "" }
            return String(first).trimmingCharacters(in: edgePunctuationCharacters)
        }

        func startsWithProtectedTerm(_ protectedTerms: Set<String>) -> Bool {
            let start = result.range.location
            let remainingLength = ns.length - start
            for term in protectedTerms {
                let termLength = (term as NSString).length
                guard termLength > 0, termLength <= remainingLength else { continue }
                let candidate = ns.substring(with: NSRange(location: start, length: termLength))
                guard candidate == term else { continue }
                let afterIndex = start + termLength
                if afterIndex == ns.length { return true }
                let nextChar = ns.substring(with: NSRange(location: afterIndex, length: 1))
                if let scalar = nextChar.unicodeScalars.first,
                   !(scalar == "_" || CharacterSet.alphanumerics.contains(scalar)) {
                    return true
                }
            }
            return false
        }

        func group(_ index: Int) -> String {
            guard index < result.numberOfRanges else { return "" }
            let range = result.range(at: index)
            guard range.location != NSNotFound else { return "" }
            return ns.substring(with: range)
        }
    }
}
