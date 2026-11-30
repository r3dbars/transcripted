import Foundation

/// Fixed spoken-English cleanup rules that run after the basic filler pass:
/// filler "like" / "you know", cut-off word starts, repeated phrases, spoken
/// version numbers, common compound words and product casing, a few commas and
/// question marks, and sentence capitals. Every rule is a regular expression
/// plus a short list of grammar words. No model and nothing learned at runtime.
///
/// The rules only run on text that reads as English, and only touch whole words
/// that end at whitespace (optionally after punctuation), so URLs, host names,
/// file names and paths pass through unchanged.
enum DictationSpokenCleanupRules {
    struct Output: Equatable {
        let text: String
        let removedCount: Int
    }

    static func apply(to text: String) -> Output {
        guard looksEnglish(text) else { return Output(text: text, removedCount: 0) }
        var working = text
        var removed = 0
        working = delete(fragmentRegex, in: working, removed: &removed) { _ in 1 }
        for repeats in [repeatRegex, repeatedWordRegex] {
            working = replace(repeats, in: working, removed: &removed) { match, removedHere in
                // Said three times or more is emphasis ("way way way"), and so is a protected word in a
                // phrase ("no no no no"); a regex can't see either, so check the words around the match.
                let phrase = match.group(1).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                guard !phrase.allSatisfy(intentionalRepeatWords.contains) else { return match.group(0) }
                guard !match.isInsideLongerRun(wordCount: phrase.count) else { return match.group(0) }
                removedHere += match.group(1).split(whereSeparator: \.isWhitespace).count
                return ""
            }
        }
        working = replace(likeRegex, in: working, removed: &removed) { match, removedHere in
            removedHere += 1
            return match.group(0).hasPrefix(",") ? " " : ""
        }
        working = replace(youKnowRegex, in: working, removed: &removed) { match, removedHere in
            removedHere += 2
            return match.group(0).hasPrefix(",") ? " " : ""
        }
        working = replace(youKnowAtEndRegex, in: working, removed: &removed) { match, removedHere in
            removedHere += 2
            return match.group(1)
        }
        working = delete(hedgeRegex, in: working, removed: &removed) { _ in 1 }
        working = replaceMatches(versionRegex, in: working) { spokenVersion($0.group(0)) }
        working = replaceMatches(compoundRegex, in: working) { compounds[$0.group(0)] ?? $0.group(0) }
        working = replaceMatches(brandRegex, in: working) { brands[$0.group(0)] ?? $0.group(0) }
        working = substitute(pronounContractionRegex, in: working, with: "I")
        working = substitute(openerCommaRegex, in: working, with: "$1,")
        working = substitute(softOpenerCommaRegex, in: working, with: "$1,")
        working = substitute(trailingPleaseCommaRegex, in: working, with: ",")
        working = tidy(working)
        working = questionMarks(in: working)
        working = sentenceCapitals(in: working)
        return Output(text: working, removedCount: removed)
    }

    // MARK: - Language gate

    /// Common English words that are rare as whole words in the other languages Parakeet transcribes.
    /// Short words that are ordinary in Spanish, Portuguese, Italian, Polish or Dutch ("a", "i", "in",
    /// "is", "on", "me", "do", "to", "we", "of", "be", "or", "if", "so", "was", "will") aren't markers.
    private static let englishMarkers: Set<String> = [
        "the", "and", "you", "that", "this", "with", "it", "it's", "i'm", "i'll", "i've", "don't", "can", "can't",
        "would", "should", "could", "just", "what", "how", "why", "when", "there", "about", "your", "they",
        "are", "were", "have", "has", "not", "but", "get", "want", "need", "make", "let's", "like", "think",
        "know", "thanks", "thank", "yeah", "okay", "please", "hey", "that's", "there's", "we're", "you're",
        "going", "really", "something", "because", "right", "look", "our", "from", "which", "their", "did",
        "they're", "these", "those", "wanna", "gonna", "see", "help", "little", "than", "then", "some", "here",
        "where", "who", "doing", "been", "my", "him", "her", "his"
    ]

    /// Two English marker words, making up at least an eighth of the words. English dictation runs
    /// far above that; Spanish, Portuguese, French, German, Dutch, Polish and Italian sit near zero.
    static func looksEnglish(_ text: String) -> Bool {
        let words = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0 == "'") })
        guard !words.isEmpty else { return false }
        let markers = words.filter { englishMarkers.contains(String($0)) }.count
        return markers >= 2 && markers * 8 >= words.count
    }

    // MARK: - Word lists

    /// "like" stays after these: verbs of seeming, "something like", "I like", "would like",
    /// "might like", "was like" (quoting), "a like button".
    private static let likeKeepBefore = alternation("""
        everything everybody something anything somebody everyone someone anybody feeling sounded nothing \
        looking exactly doesn't people smells looked really they'd anyone nobody tastes what's acting things \
        person sounds seemed didn't liked sound stuff likes you'd don't taste users thing would types looks \
        whats seems sorta feels tools being they acts kind felt much type also apps less does feel ones look \
        what just seem else more sort been we'd she lot not i'd one act who you we he i u was were might may \
        won't wouldn't will shall must a an
        """)
    /// Words ending in "s" that aren't plural nouns or verbs. After any other "-s" word ("customers like",
    /// "looks like", "says like") "like" is kept; in real dictation that "like" is filler only a third of the time.
    private static let notPlural = alternation("""
        is this was as its yes does has his us thus plus perhaps always sometimes less unless across towards \
        basically seriously obviously previous various guess process access whereas
        """)
    /// "like" stays before these ("like that", "like to", "like it", "like, hey").
    private static let likeKeepAfter = alternation("""
        something anything magic those these crazy okay hell yeah this shit them that her new him hey for \
        and wow or ok oh yo me so it to us
        """)
    private static let approximateNumbers = alternation("""
        one two three four five six seven eight nine ten twenty thirty forty fifty hundred half
        """)
    private static let subjects = alternation("i you we they he she people who users u i'd would")
    /// "you know" stays after these ("do you know", "if you know", "since you know the code").
    private static let youKnowKeepBefore = alternation("""
        probably whether already letting doesn't really should didn't never don't y'all might could would \
        what they will both dont even lets does all who you may let did can how now as if do ya we to i \
        since think because bet hope guess assume sure that
        """)
    /// "you know" stays before these ("you know what", "you know how", "you know it").
    private static let youKnowKeepAfter = alternation("""
        everything something anything whether nothing exactly better those which where their these about \
        what some your more when much this each them that who her any you too why him our how his if me it us my
        """)
    /// Real one- and two-letter words, never treated as a cut-off start.
    private static let realShortWords = alternation("""
        be as if do me an hi id uh he it am on is up um pr no or ok of oh go so ux at by we to us in ui my ai a i \
        ex al ed ma pa ya ye yo ah eh hm mm ad ax em en er es et ow
        """)
    /// Words people repeat on purpose ("that that", "had had", "no no", "in in" after a verb).
    private static let intentionalRepeats = alternation(intentionalRepeatWords.sorted().joined(separator: " "))
    private static let intentionalRepeatWords: Set<String> = Set("""
        please really again okay many long yeah over more very that much far yes hey off out bye had too and \
        no ok go so ha on is in up down do did
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// Number words are never collapsed ("seven seven three") and never cut by the repeat rules.
    private static let numberTokens = alternation("""
        zero oh one two three four five six seven eight nine ten eleven twelve twenty thirty forty fifty sixty \
        seventy eighty ninety hundred thousand million dot point
        """)

    /// Lowercase spoken forms only, so casing the speaker or a dictionary entry chose is left alone.
    private static let compounds: [String: String] = [
        "code base": "codebase", "wait list": "waitlist", "local host": "localhost", "on device": "on-device",
        "mac os": "macOS", "chat gpt": "ChatGPT", "web site": "website", "you tube": "YouTube",
        "git hub": "GitHub", "open ai": "OpenAI", "type script": "TypeScript", "java script": "JavaScript",
        "air pods": "AirPods", "x code": "Xcode", "work flow": "workflow", "end point": "endpoint",
        "data base": "database", "dead line": "deadline", "e mail": "email"
    ]

    /// Product names and acronyms that are never ordinary lowercase English words.
    private static let brands: [String: String] = {
        let words = """
            Google Microsoft Amazon Facebook Instagram YouTube iPhone iPad iOS macOS MacBook AirPods GitHub \
            ChatGPT OpenAI Anthropic Claude Gemini Gmail Figma LinkedIn TikTok Reddit Discord WhatsApp Netflix \
            Spotify Android Linux JavaScript TypeScript Python SwiftUI Xcode API APIs URL URLs UI UX AI PR PRs \
            PDF PDFs CSS HTML JSON SQL CLI SDK SDKs LLM LLMs iCloud FaceTime Firefox Monday Tuesday Wednesday \
            Thursday Friday Saturday Sunday January February April June July September October November December \
            English Spanish Wi-Fi Bluetooth Siri TestFlight GPU CPU iMessage
            """
        var map: [String: String] = [:]
        for word in words.split(whereSeparator: \.isWhitespace) {
            map[word.lowercased()] = String(word)
        }
        return map
    }()

    private static let numberWords: [String: String] = [
        "zero": "0", "oh": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12"
    ]

    private static let leadingDiscourseWords: Set<String> = [
        "yeah", "and", "so", "but", "also", "okay", "ok", "hey", "like", "then", "or", "alright", "oh",
        "well", "now", "actually", "just", "wait"
    ]

    // MARK: - Patterns

    /// Letters, digits and apostrophes make a word.
    private static let word = #"[\p{L}\p{N}'’]+"#
    /// A word ends at whitespace or the end of the text, optionally after closing punctuation.
    /// "api.example.com", "config.json" and "github.com/x" therefore never count as the word before the dot.
    private static let end = #"(?=[,.!?;:"”)\]]*(?:\s|$))"#
    /// A word that isn't a number: digits, number words and "dot"/"point" never repeat-collapse.
    private static let wordNotNumber = #"(?!(?:\#(numberTokens))\#(end))(?!\p{N})\#(word)"#
    /// Repeats only start at a sentence start, a lowercase word or "I", so "Bora Bora" and
    /// "May may" (a name, then the verb) stay.
    private static let repeatStart =
        #"(?<!\S)(?:(?=(?-i:\p{Ll}|I[\s'’]))|(?:(?<=^)|(?<=[.!?]\s))(?=(?:\#(sentenceStartRepeats))\#(end)))"#
    /// At a sentence start a capital is normal, so a repeat may start capitalized there, but only with
    /// a function word ("Can you can you…", "The the…"); "Duran Duran" and "Thank you thank you" stay.
    private static let sentenceStartRepeats = alternation("""
        can could would should the a an we you it it's what how why is are do does this my our let's i i'm
        """)

    /// "re rebuild", "t take": a lowercase one- or two-letter start of the next lowercase word.
    /// Capitals ("vitamin D", "Plan B", "Al also") are never touched.
    private static let fragmentRegex = regex(
        #"(?<!\S)(?!(?:\#(realShortWords))\#(end))([a-z]{1,2}) (?=\1[a-z]{2,}\#(end))"#,
        caseInsensitive: false
    )
    /// "can you can you open": a two- to four-word phrase said twice in a row with nothing between.
    /// Never three times ("way way way"), never across punctuation.
    private static let repeatRegex = regex(
        #"\#(repeatStart)((?:\#(wordNotNumber) ){1,3}\#(wordNotNumber)) (?=\1\#(end)(?! \1\#(end)))"#
    )
    /// A single word said twice ("the the"), but not "that that", "had had" or "way way way".
    private static let repeatedWordRegex = regex(
        #"\#(repeatStart)(?!(?:\#(intentionalRepeats))\#(end))(\#(wordNotNumber)) (?=\1\#(end)(?! \1\#(end)))"#
    )
    /// Filler "like". Kept after verbs of seeming, subjects and modals; before that/this/to/it, a number,
    /// or a capitalized name ("languages like Python", "like Bob did"). ", like, " closes up to one space.
    private static let likeRegex = regex(
        #"(?:(?<=[\p{L}\p{N}])(?<!\b(?:\#(likeKeepBefore)))(?<!\b(?!(?:\#(notPlural))\b)[\p{L}]{1,30}s),[ \t](?=like,)|(?<!\S))"#
            + #"(?=like\#(end))(?<!\b(?:\#(likeKeepBefore))[ \t])(?<!\b(?:\#(likeKeepBefore)),[ \t])"#
            + #"(?<!\b(?!(?:\#(notPlural))\b)[\p{L}]{1,30}s,[ \t])"#
            + #"(?<!\b(?:\#(subjects)) (?:kinda|sorta|really|actually|just) )(?<!\b(?:\#(subjects)) (?:kind|sort) of )"#
            + #"(?<!\b(?!(?:\#(notPlural))[ ])[\p{L}]{1,30}s )"#
            + #"like(?![.!?])(?!,? (?:\#(likeKeepAfter))\#(end))(?!,? (?-i:(?!I[\s'’])\p{Lu}))"#
            + #"(?!,? (?:[\d$£€]|(?:\#(approximateNumbers))\#(end)|a (?:hundred|couple|few)\#(end)))(?!,?\s*$),?[ \t]?"#
    )
    /// Filler "you know". Kept after do/if/let/since/think and before what/how/it or a name.
    private static let youKnowRegex = regex(
        #"(?:(?<=[\p{L}\p{N}])(?<!\b(?:\#(youKnowKeepBefore))),[ \t](?=you know,)|(?<!\S))(?=you know\#(end))"#
            + #"(?<!\b(?:\#(youKnowKeepBefore))[ \t])(?<!\b(?:\#(youKnowKeepBefore)),[ \t])"#
            + #"you know(?![.!?])(?!,? (?:\#(youKnowKeepAfter))\#(end))(?!,? (?-i:(?!I[\s'’])\p{Lu}))(?!,?\s*$),?[ \t]?"#
    )
    /// ", you know." at the end of a sentence.
    private static let youKnowAtEndRegex = regex(
        #"(?<=[\p{L}\p{N}])(?<!\b(?:\#(youKnowKeepBefore))),? you know([.!?])(?=\s|$)"#
    )
    /// Hedges used as filler before an action ("I want you to essentially rebuild it", "Basically, …").
    private static let hedgeRegex = regex(
        #"(?:(?<=^)|(?<=[.!?] )|(?<=\b(?:to|you|i|we|they|can|could|would|should|will|just|and|but) ))"#
            + #"(?:essentially|basically),? (?=\p{L})"#
    )
    /// "five dot five" → 5.5, "one dot one dot seven zero" → 1.1.70.
    private static let versionRegex = regex(
        #"(?<!\S)(?:\#(numberPart))(?: dot (?:\#(numberPart))(?: (?:\#(numberDigit)))?)+\#(end)"#
    )
    private static let numberDigit = "zero|one|two|three|four|five|six|seven|eight|nine"
    private static let numberPart = #"\d+|zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|oh"#
    private static let compoundRegex = regex(
        #"(?<!\S)(?:\#(alternation(compounds.keys.joined(separator: "\n"), separator: "\n")))\#(end)"#,
        caseInsensitive: false
    )
    private static let brandRegex = regex(
        #"(?<!\S)(?:\#(alternation(brands.keys.joined(separator: "\n"), separator: "\n")))\#(end)"#,
        caseInsensitive: false
    )
    /// Lowercase "i'm", "i'd", "i'll", "i've". A bare "i" is left alone; in code it's a loop variable.
    private static let pronounContractionRegex = regex(#"(?<!\S)i(?=['’](?:m|d|ll|ve)\#(end))"#, caseInsensitive: false)
    /// "Yeah I think" → "Yeah, I think" at a sentence start, when at least two more words follow.
    private static let openerCommaRegex = regex(
        #"(?:(?<=^)|(?<=[.!?] ))(yeah|yep|okay|alright|hey|oh|hmm)(?= (?!(?:so|and|but|yeah|okay)\#(end))\#(word),? \#(word))"#
    )
    /// "Also we should…" → "Also, we should…", only before a subject, "let's" or "can".
    private static let softOpenerCommaRegex = regex(
        #"(?:(?<=^)|(?<=[.!?] ))(also|actually|honestly|anyway|great|perfect|awesome)"#
            + #"(?= (?:i|you|we|they|he|she|let's|can)\#(end) \#(word))"#
    )
    /// "Can you merge it please." → "Can you merge it, please."
    private static let trailingPleaseCommaRegex = regex(
        #"(?<=[\p{L}\p{N}])(?<!\b(?:even|as))(?= (?:please|though)(?:[.!?]|\s*$))"#
    )
    private static let doubleCommaRegex = regex(#",\s*,"#)
    private static let commaBeforeStopRegex = regex(#",(?=[.!?])"#)
    private static let spaceBeforePunctuationRegex = regex(#"[ \t]+(?=[,.!?;:])"#)
    private static let spaceBeforeNewlineRegex = regex(#"[ \t]+(?=\n)"#)
    private static let repeatedSpaceRegex = regex(#"[ \t]{2,}"#)
    private static let leadingCommaRegex = regex(#"^[\s,]+"#)

    private static let questionStarts: [NSRegularExpression] = [
        #"^(can|could|would|will|should|shall|may) (you|we|i|they|he|she|it|this|that|there|someone|anyone|u)\b"#,
        #"^do (you|we|i|they|u|y'all|people|users)\b"#,
        #"^(does|did) (it|this|that|he|she|anyone|someone|you|we|i|they|everything|anything)\b"#,
        #"^(is|are|was|were) (you|we|it|this|that|there|they|he|she|these|those)\b(?! (is|are|was)\b)"#,
        #"^(have|has) (you|we|they|it|anyone|this)\b"#,
        #"^am i\b"#,
        #"^(isn't|aren't|wasn't|don't|doesn't|didn't|won't|wouldn't|can't|couldn't|shouldn't|haven't|hasn't) (you|we|i|it|they|this|that|there)\b"#,
        #"^(what's|how's|where's|who's|why's|what're|how're|how come|why)\b(?! (i|we|you|they|he|she|it|the|this|that|my|our|your) (want|need|think|said|mean|like|did)\b)"#,
        #"^(what|how|why|where|when|who|which) (do|does|did|is|are|was|were|can|could|would|should|will|have|has|about|if|else|happens|happened|kind of|sort of|much|many|long|often)\b"#,
        #"^(any|got) (ideas|thoughts|questions)\b"#
    ].map { regex($0) }
    /// "what I want is…" and "how we did it…" are statements, not questions.
    private static let embeddedClause = regex(
        #"^(what|how|why|where|when|who|which) (i|we|you|they|he|she|it|the|this|that|my|our|your)\b(?! (do|does|did|is|are|was|were|can|could|would|should|will|think|thought)\b)"#
    )
    /// A sentence ends at . ! or ? followed by whitespace or the end, or at a line break,
    /// so "5.5" and "example.com" stay inside one and a question mark never jumps paragraphs.
    private static let sentenceRegex = regex(#"(?:[^.!?\n]|[.!?](?=[^\s.!?]))+[.!?]*"#)
    private static let sentenceStartRegex = regex(
        #"(?:(?<=^)|(?<=[.!?]\s{1,3}))(?<!(?i:\b(?:i\.e|e\.g|etc|vs|mr|mrs|ms|dr|st|approx|cf|a\.m|p\.m|u\.s|u\.k))\.\s)(\p{Ll})(\S*)"#,
        caseInsensitive: false
    )

    // MARK: - Steps

    private static func tidy(_ text: String) -> String {
        var working = text
        working = substitute(doubleCommaRegex, in: working, with: ",")
        working = substitute(commaBeforeStopRegex, in: working, with: "")
        working = substitute(spaceBeforePunctuationRegex, in: working, with: "")
        working = substitute(spaceBeforeNewlineRegex, in: working, with: "")
        working = substitute(repeatedSpaceRegex, in: working, with: " ")
        working = substitute(leadingCommaRegex, in: working, with: "")
        return working.trimmingCharacters(in: .whitespaces)
    }

    /// Turns a closing period into a question mark on short sentences that open like a question
    /// ("can you…", "is this…", "what do…"). Long run-ons are left alone; they drift too often.
    private static func questionMarks(in text: String) -> String {
        replaceMatches(sentenceRegex, in: text) { match in
            let sentence = match.group(0)
            let body = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            let isLast = match.result.range.upperBound == (text as NSString).length
            if isLast, let last = body.last, last.isLetter || last.isNumber {
                // A short last sentence with no closing mark: add the question mark when it reads as one.
                return isQuestion(body) ? sentence.replacingOccurrences(of: body, with: body + "?") : sentence
            }
            guard body.hasSuffix(".") && !body.hasSuffix("..") else { return sentence }
            guard isQuestion(String(body.dropLast())) else { return sentence }
            guard let dot = sentence.lastIndex(of: ".") else { return sentence }
            var output = sentence
            output.replaceSubrange(dot...dot, with: "?")
            return output
        }
    }

    private static func isQuestion(_ sentence: String) -> Bool {
        var words = sentence.split(whereSeparator: \.isWhitespace).map(String.init)
        // A name or greeting before a comma ("Sam, can you…") doesn't change the question.
        if let first = words.first, first.hasSuffix(","), words.count > 2 { words.removeFirst() }
        var lowered = words.map {
            $0.lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",;:\"”“()"))
        }
        while lowered.count > 1, leadingDiscourseWords.contains(lowered[0]) { lowered.removeFirst() }
        guard (2...18).contains(lowered.count) else { return false }
        let joined = lowered.joined(separator: " ")
        guard !joined.hasPrefix("why don't") else { return false }
        let range = NSRange(joined.startIndex..<joined.endIndex, in: joined)
        guard questionStarts.contains(where: { $0.firstMatch(in: joined, range: range) != nil }) else { return false }
        return embeddedClause.firstMatch(in: joined, range: range) == nil
    }

    /// Capitalizes the first word of each sentence, except words that are cased on purpose
    /// (iPhone, macOS), words after an abbreviation ("i.e. the"), and anything that looks like
    /// a URL, path, handle or file name.
    private static func sentenceCapitals(in text: String) -> String {
        replaceMatches(sentenceStartRegex, in: text) { match in
            let first = match.group(1), rest = match.group(2)
            let token = first + rest
            let casedOnPurpose = rest.contains(where: \.isUppercase)
            let codeLike = token.rangeOfCharacter(from: CharacterSet(charactersIn: "/@:_#`\\")) != nil
                || token.dropLast().contains(".")
            guard !casedOnPurpose && !codeLike else { return match.group(0) }
            return first.uppercased() + rest
        }
    }

    private static func spokenVersion(_ phrase: String) -> String {
        let parts = phrase.lowercased().components(separatedBy: " dot ")
        let digits = parts.map { part in
            part.split(separator: " ").map { numberWords[String($0)] ?? String($0) }.joined()
        }
        return digits.joined(separator: ".")
    }

    // MARK: - Regex helpers

    /// Longest-first alternation of the words; any word with an apostrophe also matches the curly one.
    private static func alternation(_ words: String, separator: Character = " ") -> String {
        let items = words.split(whereSeparator: { $0 == separator || $0.isNewline || (separator == " " && $0.isWhitespace) })
            .map(String.init)
        let withCurly = items + items.filter { $0.contains("'") }.map { $0.replacingOccurrences(of: "'", with: "’") }
        return withCurly
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .sorted { $0.count > $1.count }
            .joined(separator: "|")
    }

    private static func regex(_ pattern: String, caseInsensitive: Bool = true) -> NSRegularExpression {
        // Patterns are fixed at build time; a typo is a programmer error the tests catch.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    private static func delete(
        _ regex: NSRegularExpression,
        in text: String,
        removed: inout Int,
        count: (String) -> Int
    ) -> String {
        replace(regex, in: text, removed: &removed) { match, removedHere in
            removedHere += count(match.group(0))
            return ""
        }
    }

    private static func replace(
        _ regex: NSRegularExpression,
        in text: String,
        removed: inout Int,
        transform: (Match, inout Int) -> String
    ) -> String {
        var removedHere = 0
        let output = replaceMatches(regex, in: text) { transform($0, &removedHere) }
        removed += removedHere
        return output
    }

    private static func substitute(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func replaceMatches(
        _ regex: NSRegularExpression,
        in text: String,
        transform: (Match) -> String
    ) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        guard !matches.isEmpty else { return text }
        var output = ""
        var cursor = text.startIndex
        for result in matches {
            guard let matchRange = Range(result.range, in: text) else { continue }
            output += text[cursor..<matchRange.lowerBound]
            output += transform(Match(result: result, text: text))
            cursor = matchRange.upperBound
        }
        output += text[cursor...]
        return output
    }

    private struct Match {
        let result: NSTextCheckingResult
        let text: String

        /// True when the doubled phrase at this match is part of a run of three or more copies,
        /// counting copies before the match and after it, whatever word the run starts on.
        func isInsideLongerRun(wordCount n: Int) -> Bool {
            let ns = text as NSString
            func words(_ string: String) -> [String] {
                string.split(whereSeparator: \.isWhitespace).map {
                    $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;:\"”)"))
                }
            }
            let before = Array(words(ns.substring(to: result.range.location)).suffix(2 * n))
            let after = Array(words(ns.substring(from: result.range.location)).prefix(4 * n))
            let all = before + after
            var left = before.count
            while left > 0, left - 1 + n < all.count, all[left - 1] == all[left - 1 + n] { left -= 1 }
            var right = before.count + 2 * n
            while right < all.count, all[right] == all[right - n] { right += 1 }
            return right - left >= 3 * n
        }

        func group(_ index: Int) -> String {
            guard index < result.numberOfRanges,
                  let range = Range(result.range(at: index), in: text) else { return "" }
            return String(text[range])
        }
    }
}
